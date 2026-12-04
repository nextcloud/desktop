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

namespace
{
bool isIpv6Address(const QString &candidate)
{
    QHostAddress address;
    return address.setAddress(candidate) && address.protocol() == QAbstractSocket::IPv6Protocol;
}

// Generic operating system path segments carry no identity, so keep them readable for support.
bool isStructuralPathSegment(const QString &segment)
{
    // Canonical casing on purpose: "/media" is a Linux mount point, but a user folder named "Media" is content.
    static const QSet<QString> wellKnown = {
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
    return std::lower_bound(children.cbegin(), children.cend(), unicode, [](const auto &entry, const char16_t value) {
        return entry.first < value;
    });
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
}

namespace OCC
{
void Anonymizer::seedUser(const QString &user)
{
    if (user.isEmpty()) {
        return;
    }
    addLiteral(user, tokenFor(user, Category::User));
}

void Anonymizer::seedServer(const QString &url)
{
    const auto host = QUrl(url).host();
    const auto value = host.isEmpty() ? url : host;
    if (value.isEmpty()) {
        return;
    }
    addLiteral(value, tokenFor(value, Category::Server));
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
    addLiteral(trimmedPath, token, EdgeRule::NonWord);

    // Logs on Windows may print the same path with native separators, so keep them in the token too.
    auto backslashPath = trimmedPath;
    backslashPath.replace(QLatin1Char('/'), QLatin1Char('\\'));
    if (backslashPath != trimmedPath) {
        auto backslashToken = token;
        backslashToken.replace(QLatin1Char('/'), QLatin1Char('\\'));
        addLiteral(backslashPath, backslashToken, EdgeRule::NonWord);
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
    addLiteral(name, token, edgeRule);

    const auto percentEncodedName = QString::fromLatin1(QUrl::toPercentEncoding(name));
    if (percentEncodedName != name) {
        addLiteral(percentEncodedName, token, edgeRule);
    }
}

void Anonymizer::seedApplicationName(const QString &name)
{
    if (name.isEmpty()) {
        return;
    }
    addLiteral(name, tokenFor(name, Category::Application));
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
        return anonymizeIps(text); // no literal seeded
    }

    QString result;
    result.reserve(text.size());
    qsizetype copiedUntil = 0;
    qsizetype position = 0;
    while (position < text.size()) {
        QString token;
        const auto matchLength = _firstCharacters.test(text.at(position).unicode()) ? longestMatchAt(text, position, token) : 0;
        if (matchLength == 0) {
            ++position;
            continue;
        }

        result.append(QStringView{text}.mid(copiedUntil, position - copiedUntil));
        result.append(token);
        position += matchLength;
        copiedUntil = position;
    }
    result.append(QStringView{text}.mid(copiedUntil));
    return anonymizeIps(result);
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

QString Anonymizer::tokenFor(const QString &real, Category category)
{
    if (const auto existing = _values.constFind(real); existing != _values.constEnd()) {
        return existing.value();
    }

    QString token;
    switch (category) {
    case Category::User:
        token = QStringLiteral("user%1").arg(++_userCounter);
        break;
    case Category::Server:
        token = QStringLiteral("server%1.example").arg(++_serverCounter);
        break;
    case Category::Application:
        token = QStringLiteral("app%1").arg(++_appCounter);
        break;
    case Category::Ip:
        token = QStringLiteral("127.0.0.%1").arg(++_ipCounter);
        break;
    case Category::Directory:
        token = QStringLiteral("dir_%1").arg(++_dirCounter);
        break;
    case Category::File: {
        const auto dot = real.lastIndexOf(QLatin1Char('.'));
        const auto extension = dot > 0 ? real.mid(dot) : QString();
        token = QStringLiteral("file_%1%2").arg(++_fileCounter).arg(extension);
        break;
    }
    }

    _values.insert(real, token);
    return token;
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
    if (edgeRule == EdgeRule::None) {
        return true;
    }

    // A null character stands for the start or end of the text.
    const auto before = start == 0 ? QChar() : text.at(start - 1);
    const auto after = end == text.size() ? QChar() : text.at(end);
    const auto bothNonWord = !isWordCharacter(before) && !isWordCharacter(after);
    if (edgeRule == EdgeRule::NonWord) {
        return bothNonWord;
    }

    const auto isDelimiterOrEdge = [](const QChar character) {
        return character.isNull() || isPathDelimiter(character);
    };
    if (isDelimiterOrEdge(before) && isDelimiterOrEdge(after)) {
        return true;
    }
    // Names in a list like "Project/a, Project/b" have a space on one side but touch a separator on the other.
    return bothNonWord && (isPathSeparator(before) || isPathSeparator(after));
}

QString Anonymizer::anonymizeIps(const QString &text)
{
    static const QRegularExpression ipv4(QStringLiteral(R"((?<![\w.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\w.]))"));
    // Broad IPv6 candidate; validated below so log timestamps like 12:34:56 are left alone.
    // Require non identifier boundaries so C++ scope operators like Foo::Bar are not matched.
    static const QRegularExpression ipv6(
        QStringLiteral(R"((?<![0-9A-Za-z_:])(?:[0-9A-Fa-f]{0,4}:){2,}(?:\d{1,3}(?:\.\d{1,3}){3}|[0-9A-Fa-f]{0,4})(?![0-9A-Za-z_]))"));

    const auto replaceAll = [this](const QString &input, const QRegularExpression &re, bool validate) {
        QString output;
        output.reserve(input.size());
        qsizetype lastEnd = 0;
        auto it = re.globalMatch(input);
        while (it.hasNext()) {
            const auto match = it.next();
            const auto candidate = match.captured();
            output.append(QStringView{input}.mid(lastEnd, match.capturedStart() - lastEnd));
            lastEnd = match.capturedEnd();

            if (candidate.startsWith(QLatin1String("127.0.0."))) {
                output.append(candidate); // loopback or a token we already generated
                continue;
            }
            if (_protectedValues.contains(candidate)) {
                output.append(candidate); // protected value, e.g. a version number shaped like an IP
                continue;
            }
            if (validate) {
                // The candidate holds hex digits, colons and an optional dotted IPv4 tail, so any non colon counts.
                const auto hasHexDigit = candidate.count(QLatin1Char(':')) != candidate.size();
                if (!hasHexDigit || !isIpv6Address(candidate)) {
                    output.append(candidate); // a timestamp, or the empty "::" address which carries nothing
                    continue;
                }
            }
            output.append(tokenFor(candidate, Category::Ip));
        }
        output.append(QStringView{input}.mid(lastEnd));
        return output;
    };

    auto result = replaceAll(text, ipv6, true);
    result = replaceAll(result, ipv4, false);
    return result;
}

} // namespace OCC
