/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "archive/anonymizer.h"

#include <QAbstractSocket>
#include <QHostAddress>
#include <QRegularExpression>
#include <QStringList>
#include <QStringView>
#include <QUrl>

#include <algorithm>
#include <array>
#include <cctype>
#include <optional>

namespace
{
// Logs and paths do not keep the casing a name was registered with, so every common spelling is seeded.
QStringList caseVariants(const QString &value)
{
    const auto lower = value.toLower();
    // Declared as QString, because auto would keep a QStringBuilder that points at temporaries.
    const QString capitalized = lower.left(1).toUpper() + lower.mid(1);
    QStringList variants{value};
    for (const auto &variant : {lower, value.toUpper(), capitalized}) {
        if (variants.contains(variant)) {
            continue;
        }

        variants.append(variant);
    }
    return variants;
}

bool isIpv6Address(const QString &candidate)
{
    QHostAddress address;
    return address.setAddress(candidate) && address.protocol() == QAbstractSocket::IPv6Protocol;
}

// Generic operating system path segments carry no identity, so keep them readable for support.
bool isStructuralPathSegment(const QString &segment)
{
    // Canonical casing on purpose: "/media" is a Linux mount point, but a user folder named "Media" is content.
    static const QSet wellKnown = {
        QStringLiteral("Users"),  QStringLiteral("home"),        QStringLiteral("Volumes"),     QStringLiteral("private"),
        QStringLiteral("var"),    QStringLiteral("tmp"),         QStringLiteral("mnt"),         QStringLiteral("media"),
        QStringLiteral("opt"),    QStringLiteral("srv"),         QStringLiteral("Library"),     QStringLiteral("Application Support"),
        QStringLiteral("Caches"), QStringLiteral("Preferences"), QStringLiteral("ProgramData"), QStringLiteral("AppData"),
        QStringLiteral("Local"),  QStringLiteral("LocalLow"),    QStringLiteral("Roaming"),
    };

    if (segment.size() == 2 && segment.at(1) == QLatin1Char(':') && segment.at(0).isLetter()) {
        return true;
    }
    return wellKnown.contains(segment);
}

// A segment is treated as a file when it has an extension or is a dotfile; everything else is a directory.
bool isFilePathSegment(const QString &segment)
{
    return segment.startsWith(QLatin1Char('.')) || segment.lastIndexOf(QLatin1Char('.')) > 0;
}

constexpr auto noChildIndex = -1;

using ChildEntries = std::vector<std::pair<char16_t, int>>;

ChildEntries::const_iterator lowerBoundChild(const ChildEntries &children, const char16_t unicode)
{
    return std::ranges::lower_bound(children, unicode, std::ranges::less{}, &ChildEntries::value_type::first);
}

bool isWordCharacter(const QChar character)
{
    return character.isLetterOrNumber() || character == QLatin1Char('_');
}

bool isPathSeparator(const QChar character)
{
    return character == QLatin1Char('/') || character == QLatin1Char('\\');
}

bool isPathDelimiter(const QChar character)
{
    return isPathSeparator(character) || character == QLatin1Char('"') || character == QLatin1Char('\'');
}

// QDebug prints the non ASCII bytes of a QByteArray, such as a journal path, as \xNN
// and closes the string with "" before a hex digit that follows an escape.
QString byteArrayDebugForm(const QString &value)
{
    QString escaped;
    auto followsEscape = false;
    for (const auto byte : value.toUtf8()) {
        const auto unsignedByte = static_cast<uchar>(byte);
        if (unsignedByte >= 0x80) {
            escaped.append(QLatin1String("\\x")).append(QString::number(unsignedByte, 16).toUpper());
            followsEscape = true;
            continue;
        }
        if (followsEscape && std::isxdigit(unsignedByte)) {
            escaped.append(QLatin1String("\"\""));
        }
        escaped.append(QLatin1Char(byte));
        followsEscape = false;
    }
    return escaped;
}
}

namespace OCC
{
void Anonymizer::seedUser(const QString &user)
{
    if (user.isEmpty() || _protectedValues.contains(user)) {
        return;
    }
    addLiteralWithEncodedForm(user, tokenFor(user, Category::User), edgeRuleForSeed(user), {}, true);
}

void Anonymizer::seedServer(const QString &url)
{
    const auto host = QUrl(url).host();
    const auto value = host.isEmpty() ? url : host;
    if (value.isEmpty() || _protectedValues.contains(value)) {
        return;
    }
    addLiteralWithEncodedForm(value, tokenFor(value, Category::Server), EdgeRule::Anywhere, {}, true);
}

void Anonymizer::seedPath(const QString &path)
{
    // A trailing slash would stop the literal matching a root that is followed by a quote or a comma.
    auto trimmedPath = path;
    while (trimmedPath.size() > 1 && trimmedPath.endsWith(QLatin1Char('/'))) {
        trimmedPath.chop(1);
    }

    const auto token = anonymizePath(trimmedPath);
    if (token == trimmedPath) {
        return; // empty, "/" or only generic segments, nothing to hide
    }
    addLiteralWithEncodedForm(trimmedPath, token, EdgeRule::NonWord, "/", true);

    // Logs on Windows may print the same path with native separators, so keep them in the token too.
    auto backslashPath = trimmedPath;
    backslashPath.replace(QLatin1Char('/'), QLatin1Char('\\'));
    if (backslashPath != trimmedPath) {
        auto backslashToken = token;
        backslashToken.replace(QLatin1Char('/'), QLatin1Char('\\'));

        // QDebug prints every backslash of a string twice.
        const auto doubleBackslashes = [](QString text) {
            return text.replace(QLatin1Char('\\'), QLatin1String("\\\\"));
        };
        for (const auto &variant : caseVariants(backslashPath)) {
            addLiteral(variant, backslashToken, EdgeRule::NonWord);
            addLiteral(doubleBackslashes(variant), doubleBackslashes(backslashToken), EdgeRule::NonWord);
        }
    }
}

void Anonymizer::seedName(const QString &name, const bool isDirectory)
{
    if (name.isEmpty() || _protectedValues.contains(name)) {
        return;
    }

    const auto token = tokenFor(name, isDirectory ? Category::Directory : Category::File);
    // A dotted name is a file like "photo.jpeg" and rarely prose; a plain word such as "data" needs a delimiter.
    const auto edgeRule = name.contains(QLatin1Char('.')) ? EdgeRule::NonWord : EdgeRule::Delimiter;
    addLiteralWithEncodedForm(name, token, edgeRule);
}

void Anonymizer::seedApplicationName(const QString &name)
{
    if (name.isEmpty() || _protectedValues.contains(name)) {
        return;
    }
    addLiteralWithEncodedForm(name, tokenFor(name, Category::Application), edgeRuleForSeed(name), {}, true);
}

void Anonymizer::protect(const QString &value)
{
    if (value.isEmpty()) {
        return;
    }

    _protectedValues.insert(value);
    _values.remove(value); // an earlier pseudonym never appears in the archive, so keep it out of the lookup table
    // Maps to itself, so the longest match wins over shorter seeds inside it, e.g. user "sync" in ".sync-exclude.lst".
    // It matches anywhere, which is harmless because the replacement is the same text.
    addLiteral(value, value);
}

QString Anonymizer::anonymizeText(const QString &text)
{
    if (_nodes.size() == 1) {
        return anonymizeIps(anonymizeEmailsAndHosts(text)); // no literal seeded
    }

    QString result;
    result.reserve(text.size());
    qsizetype copiedUntil = 0;
    qsizetype position = 0;
    // Only looked up once a seeded literal matches, so lines without one do not pay for a second IP scan.
    std::optional<std::vector<IpMatch>> ipSpans;
    while (position < text.size()) {
        QString token;
        const auto matchLength = _firstCharacters.test(text.at(position).unicode()) ? longestMatchAt(text, position, token) : 0;
        if (matchLength == 0) {
            ++position;
            continue;
        }

        // A literal may swallow a whole IP address but must not cut one, or the rest of it is no longer recognised.
        if (!ipSpans) {
            ipSpans = findIpSpans(text);
        }
        const auto matchEnd = position + matchLength;
        if (const auto cutsIpAddress = std::ranges::any_of(*ipSpans,
                                                           [position, matchEnd](const IpMatch &span) {
                                                               const auto overlaps = span.start < matchEnd && span.end > position;
                                                               return overlaps && !(position <= span.start && matchEnd >= span.end);
                                                           });
            cutsIpAddress) {
            ++position;
            continue;
        }

        result.append(QStringView{text}.mid(copiedUntil, position - copiedUntil));
        result.append(token);
        position += matchLength;
        copiedUntil = position;
    }
    result.append(QStringView{text}.mid(copiedUntil));
    return anonymizeIps(anonymizeEmailsAndHosts(result));
}

QString Anonymizer::anonymizePath(const QString &path)
{
    if (path.isEmpty()) {
        return path;
    }

    const auto segments = path.split(QLatin1Char('/'));

    QStringList out;
    out.reserve(segments.size());
    for (const auto &segment : segments) {
        if (segment.isEmpty() || isStructuralPathSegment(segment)) {
            out.append(segment);
        } else {
            out.append(tokenFor(segment, isFilePathSegment(segment) ? Category::File : Category::Directory));
        }
    }
    return out.join(QLatin1Char('/'));
}

QMap<QString, QString> Anonymizer::mapping() const
{
    QMap<QString, QString> table;
    for (auto it = _values.cbegin(); it != _values.cend(); ++it) {
        table.insert(it.key(), it.value());
    }
    return table;
}

// A single word such as "admin" must not be replaced inside "administrator", while an address, a full name or a
// display name with spaces is specific enough to match anywhere.
Anonymizer::EdgeRule Anonymizer::edgeRuleForSeed(const QString &value)
{
    const auto isSingleWord = std::ranges::none_of(value, [](const QChar character) {
        return character == QLatin1Char('@') || character == QLatin1Char('.') || character.isSpace();
    });
    return isSingleWord ? EdgeRule::NonWord : EdgeRule::Anywhere;
}

QString Anonymizer::tokenFor(const QString &real, const Category category)
{
    if (const auto existing = _values.constFind(real); existing != _values.constEnd()) {
        return existing.value();
    }

    // Indexed by Category. A file keeps its extension, which is appended after the counter.
    static const std::array<QString, std::tuple_size_v<decltype(_counters)>> patterns = {
        QStringLiteral("user%1"),
        QStringLiteral("server%1.example"),
        QStringLiteral("app%1"),
        QStringLiteral("127.0.0.%1"),
        QStringLiteral("dir_%1"),
        QStringLiteral("file_%1"),
        QStringLiteral("email%1@example.invalid"),
    };

    const auto categoryIndex = static_cast<std::size_t>(category);
    const auto dot = real.lastIndexOf(QLatin1Char('.'));
    const auto extension = category == Category::File && dot > 0 ? real.mid(dot) : QString();

    // A pseudonym equal to its own real value would leave the name readable, so the counter moves on.
    QString token;
    do {
        token = patterns[categoryIndex].arg(++_counters[categoryIndex]) + extension;
    } while (token == real);

    _values.insert(real, token);
    return token;
}

void Anonymizer::addLiteralWithEncodedForm(const QString &real,
                                           const QString &token,
                                           const EdgeRule edgeRule,
                                           const QByteArray &keptCharacters,
                                           const bool foldCase)
{
    // Each encoder returns the spelling a log uses for a value, or the value itself when nothing changes.
    static const auto encoders = std::to_array<QString (*)(const QString &, const QByteArray &)>({
        // Request URLs spell special characters as %XX, for example "alice%40example.com".
        [](const QString &value, const QByteArray &kept) {
            return QString::fromLatin1(QUrl::toPercentEncoding(value, kept));
        },
        // QDebug and QSettings write a quote or a backslash inside a quoted string with a leading backslash.
        [](const QString &value, const QByteArray &) {
            auto escaped = value;
            return escaped.replace(QLatin1Char('\\'), QLatin1String("\\\\")).replace(QLatin1Char('"'), QLatin1String("\\\""));
        },
        [](const QString &value, const QByteArray &) {
            return byteArrayDebugForm(value);
        },
    });

    for (const auto &spelling : foldCase ? caseVariants(real) : QStringList{real}) {
        addLiteral(spelling, token, edgeRule);
        for (const auto encoder : encoders) {
            if (const auto encoded = encoder(spelling, keptCharacters); encoded != spelling) {
                addLiteral(encoded, token, edgeRule);
            }
        }
    }
}

void Anonymizer::addLiteral(const QString &real, const QString &token, const EdgeRule edgeRule)
{
    auto nodeIndex = 0;
    for (const auto character : real) {
        auto nextIndex = childIndex(nodeIndex, character);
        if (nextIndex == noChildIndex) {
            nextIndex = static_cast<int>(_nodes.size());
            _nodes.emplace_back();
            auto &children = _nodes[nodeIndex].children;
            children.insert(lowerBoundChild(children, character.unicode()), std::pair<char16_t, int>{character.unicode(), nextIndex});
        }
        nodeIndex = nextIndex;
    }

    auto &node = _nodes[nodeIndex];
    // The same string may be seeded twice, keep the looser rule so a seeded user is never hidden by a stricter one.
    node.edgeRule = node.token.isEmpty() ? edgeRule : std::min(node.edgeRule, edgeRule);
    node.token = _protectedValues.contains(real) ? real : token; // a protected value always maps to itself
    _firstCharacters.set(real.at(0).unicode());
}

int Anonymizer::childIndex(const int nodeIndex, const QChar character) const
{
    const auto &children = _nodes[nodeIndex].children;
    const auto child = lowerBoundChild(children, character.unicode());
    return child != children.cend() && child->first == character.unicode() ? child->second : noChildIndex;
}

qsizetype Anonymizer::longestMatchAt(const QString &text, const qsizetype start, QString &token) const
{
    qsizetype longestLength = 0;
    auto nodeIndex = 0;
    for (auto end = start; end < text.size(); ++end) {
        nodeIndex = childIndex(nodeIndex, text.at(end));
        if (nodeIndex == noChildIndex) {
            break;
        }

        const auto &node = _nodes[nodeIndex];
        if (!node.token.isEmpty() && hasValidEdges(text, start, end + 1, node.edgeRule)) {
            longestLength = end + 1 - start;
            token = node.token;
        }
    }
    return longestLength;
}

bool Anonymizer::hasValidEdges(const QString &text, const qsizetype start, const qsizetype end, const EdgeRule edgeRule)
{
    if (edgeRule == EdgeRule::Anywhere) {
        return true;
    }

    // A null character stands for the start or end of the text.
    const auto before = start == 0 ? QChar() : text.at(start - 1);
    const auto after = end == text.size() ? QChar() : text.at(end);
    const auto bothNonWord = !isWordCharacter(before) && !isWordCharacter(after);
    if (edgeRule == EdgeRule::NonWord) {
        return bothNonWord;
    }

    // Directory listings are joined with ", ", so a name may also precede a comma or follow a comma and a space.
    const auto followsListSeparator = before == QLatin1Char(' ') && start >= 2 && text.at(start - 2) == QLatin1Char(',');
    const auto startsAtDelimiter = before.isNull() || isPathDelimiter(before) || followsListSeparator;
    const auto endsAtDelimiter = after.isNull() || isPathDelimiter(after) || after == QLatin1Char(',');
    if (startsAtDelimiter && endsAtDelimiter) {
        return true;
    }
    // Names in a list like "Project/a, Project/b" have a space on one side but touch a separator on the other.
    return bothNonWord && (isPathSeparator(before) || isPathSeparator(after));
}

std::vector<Anonymizer::IpMatch> Anonymizer::findIpMatches(const QString &text, const bool ipv6) const
{
    static const QRegularExpression ipv4Pattern(QStringLiteral(R"((?<![\w.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?!\w|\.\d))"));
    // Broad IPv6 candidate; validated below so log timestamps like 12:34:56 are left alone.
    // Require non identifier boundaries so C++ scope operators like Foo::Bar are not matched.
    static const QRegularExpression ipv6Pattern(
        QStringLiteral(R"((?<![0-9A-Za-z_:])(?:[0-9A-Fa-f]{0,4}:){2,}(?:\d{1,3}(?:\.\d{1,3}){3}|[0-9A-Fa-f]{0,4})(?![0-9A-Za-z_]))"));

    std::vector<IpMatch> matches;
    auto iterator = (ipv6 ? ipv6Pattern : ipv4Pattern).globalMatch(text);
    while (iterator.hasNext()) {
        const auto match = iterator.next();
        const auto candidate = match.captured();
        if (candidate.startsWith(QLatin1String("127.0.0.")) || _protectedValues.contains(candidate)) {
            continue; // loopback or a token we already generated, or a protected value such as a version number shaped like an IP
        }
        if (ipv6) {
            // The candidate holds hex digits, colons and an optional dotted IPv4 tail, so any non colon counts.
            const auto hasHexDigit = candidate.count(QLatin1Char(':')) != candidate.size();
            if (!hasHexDigit || !isIpv6Address(candidate)) {
                continue; // a timestamp, or the empty "::" address which carries nothing
            }
        }
        matches.push_back({match.capturedStart(), match.capturedEnd()});
    }
    return matches;
}

std::vector<Anonymizer::IpMatch> Anonymizer::findIpSpans(const QString &text) const
{
    auto spans = findIpMatches(text, true);
    // An IPv4 tail inside an IPv6 address is part of that address.
    for (const auto &ipv4Match : findIpMatches(text, false)) {
        const auto insideIpv6 = std::ranges::any_of(spans, [&ipv4Match](const IpMatch &span) {
            return span.start < ipv4Match.end && span.end > ipv4Match.start;
        });
        if (!insideIpv6) {
            spans.push_back(ipv4Match);
        }
    }
    return spans;
}

QString Anonymizer::anonymizeEmailsAndHosts(const QString &text)
{
    // Hosts that every installation talks to identify nobody, so they stay readable for support.
    static const QSet<QString> readableHosts = {
        QStringLiteral("nextcloud.com"),
        QStringLiteral("www.nextcloud.com"),
        QStringLiteral("download.nextcloud.com"),
        QStringLiteral("nextcloud.org"),
        QStringLiteral("updates.nextcloud.org"),
        QStringLiteral("github.com"),
    };
    // The local part may not be an image scale suffix such as "icon@2x.png".
    static const QRegularExpression emailPattern(QStringLiteral(R"((?<![\w.+-])[\w.+-]+@(?!\d+x\.)(?:[\w-]+\.)+[A-Za-z]{2,}(?![\w-]))"));
    static const QRegularExpression urlHostPattern(QStringLiteral(R"(\b[A-Za-z][A-Za-z0-9+.-]*://([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+))"));

    // Replaces group 1 of every match, or the whole match when the pattern has no group.
    const auto replaceMatches = [this](const QString &input, const QRegularExpression &pattern, const Category category, const auto &isKept) {
        QString output;
        qsizetype copiedUntil = 0;
        auto iterator = pattern.globalMatch(input);
        while (iterator.hasNext()) {
            const auto match = iterator.next();
            const auto group = match.lastCapturedIndex() > 0 ? 1 : 0;
            const auto value = match.captured(group);
            if (isKept(value)) {
                continue;
            }
            output.append(QStringView{input}.mid(copiedUntil, match.capturedStart(group) - copiedUntil));
            output.append(tokenFor(value, category));
            copiedUntil = match.capturedEnd(group);
        }
        if (copiedUntil == 0) {
            return input;
        }
        output.append(QStringView{input}.mid(copiedUntil));
        return output;
    };

    // Pseudonyms of seeded servers end in ".example" and of emails in ".invalid", so they are never replaced twice.
    const auto isPseudonymOrProtected = [this](const QString &value) {
        return value.endsWith(QLatin1String(".example")) || value.endsWith(QLatin1String(".invalid")) || _protectedValues.contains(value);
    };

    auto result = text;
    if (result.contains(QLatin1Char('@'))) {
        result = replaceMatches(result, emailPattern, Category::Email, isPseudonymOrProtected);
    }
    if (result.contains(QLatin1String("://"))) {
        result = replaceMatches(result, urlHostPattern, Category::Server, [&](const QString &host) {
            // An IP address is left to the IP pass, which also knows about loopback.
            const auto isIpAddress = std::ranges::all_of(host, [](const QChar character) {
                return character.isDigit() || character == QLatin1Char('.');
            });
            return isIpAddress || readableHosts.contains(host.toLower()) || isPseudonymOrProtected(host);
        });
    }
    return result;
}

QString Anonymizer::anonymizeIps(const QString &text)
{
    const auto replaceMatches = [this](const QString &input, const bool ipv6) {
        const auto matches = findIpMatches(input, ipv6);
        if (matches.empty()) {
            return input;
        }

        QString output;
        output.reserve(input.size());
        qsizetype lastEnd = 0;
        for (const auto &match : matches) {
            output.append(QStringView{input}.mid(lastEnd, match.start - lastEnd));
            output.append(tokenFor(input.mid(match.start, match.end - match.start), Category::Ip));
            lastEnd = match.end;
        }
        output.append(QStringView{input}.mid(lastEnd));
        return output;
    };

    return replaceMatches(replaceMatches(text, true), false);
}

} // namespace OCC
