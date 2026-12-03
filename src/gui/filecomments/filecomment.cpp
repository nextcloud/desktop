/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "filecomment.h"

#include <QHash>
#include <QRegularExpression>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace OCC
{

bool FileComment::mentionsUser(const QString &userId) const
{
    return std::any_of(mentions.cbegin(), mentions.cend(), [&userId](const Mention &mention) {
        return mention.type == "user"_L1 && mention.id == userId;
    });
}

QString FileComment::displayMessage() const
{
    // Maps "@id", "@\"id\"" and "@\"type/id\"" to "@display name". Longer IDs are tried first
    // and a bare "@id" must not be followed by a character of a longer ID.
    static const auto bareIdEnd = uR"((?![\w\-@']))"_s;
    QHash<QString, QString> replacements;
    QStringList patterns;
    auto sortedMentions = mentions;
    std::sort(sortedMentions.begin(), sortedMentions.end(), [](const Mention &lhs, const Mention &rhs) {
        return lhs.id.size() > rhs.id.size();
    });
    for (const auto &mention : std::as_const(sortedMentions)) {
        if (mention.id.isEmpty() || mention.displayName.isEmpty()) {
            continue;
        }
        const auto replacement = u'@' + mention.displayName;
        const QStringList quotedMentions{u"@\""_s + mention.id + u'"', u"@\""_s + mention.type + u'/' + mention.id + u'"'};
        for (const auto &quotedMention : quotedMentions) {
            replacements.insert(quotedMention, replacement);
            patterns.append(QRegularExpression::escape(quotedMention));
        }
        const auto bareMention = u'@' + mention.id;
        replacements.insert(bareMention, replacement);
        patterns.append(QRegularExpression::escape(bareMention) + bareIdEnd);
    }
    if (patterns.isEmpty()) {
        return message;
    }

    const QRegularExpression mentionExpression(patterns.join(u'|'));
    QString result;
    qsizetype copiedUntil = 0;
    auto matches = mentionExpression.globalMatch(message);
    while (matches.hasNext()) {
        const auto match = matches.next();
        result += QStringView{message}.sliced(copiedUntil, match.capturedStart() - copiedUntil);
        result += replacements.value(match.captured());
        copiedUntil = match.capturedEnd();
    }
    result += QStringView{message}.sliced(copiedUntil);
    return result;
}

}
