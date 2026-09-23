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
    if (path.isEmpty()) {
        return;
    }
    addLiteral(path, anonymizePath(path));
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
}

QString Anonymizer::anonymizeText(const QString &text)
{
    auto result = text;
    for (const auto &entry : _literals) {
        result.replace(entry.first, entry.second);
    }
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

void Anonymizer::addLiteral(const QString &real, const QString &token)
{
    // Longest real first so a path containing a username is replaced before the bare username.
    const auto pos = std::find_if(_literals.cbegin(), _literals.cend(), [&real](const auto &entry) {
        return entry.first.size() < real.size();
    });
    _literals.insert(pos, {real, token});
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
