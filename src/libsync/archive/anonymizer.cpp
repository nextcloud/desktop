/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "archive/anonymizer.h"

#include <QStringList>
#include <QUrl>

#include <algorithm>

namespace OCC {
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

QString Anonymizer::anonymizeText(const QString &text)
{
    QString result = text;
    for (const auto &entry : _literals) {
        result.replace(entry.first, entry.second);
    }
    return result;
}

QString Anonymizer::anonymizePath(const QString &path)
{
    if (path.isEmpty()) {
        return path;
    }

    const auto segments = path.split(QLatin1Char('/'));
    auto lastIndex = -1;
    for (auto i = segments.size() - 1; i >= 0; --i) {
        if (!segments.at(i).isEmpty()) {
            lastIndex = i;
            break;
        }
    }

    QStringList out;
    out.reserve(segments.size());
    for (auto i = 0; i < segments.size(); ++i) {
        const auto &segment = segments.at(i);
        if (segment.isEmpty()) {
            out.append(segment);
        } else {
            out.append(tokenFor(segment, i == lastIndex ? Category::File : Category::Directory));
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

} // namespace OCC
