/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "krunnerfilematcher.h"

#include <QFileInfo>
#include <QJsonArray>
#include <QMimeDatabase>
#include <QUrlQuery>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace
{

constexpr auto exactNameRelevance = 1.0;
constexpr auto namePrefixRelevance = 0.8;
constexpr auto nameSubstringRelevance = 0.6;
constexpr auto otherMatchRelevance = 0.4;
// The penalty is capped below the gap between tiers, so server order never overrides a tier.
constexpr auto serverRankRelevanceStep = 0.001;
constexpr auto maximumServerRankPenalty = 0.1;

constexpr auto folderIconName = "folder"_L1;
constexpr auto serverFolderIcon = "icon-folder"_L1;
constexpr auto matchIdSeparator = u':';
constexpr auto matchIdFieldCount = 3;

bool isExactName(const QString &fileName, const QString &query)
{
    return fileName.compare(query, Qt::CaseInsensitive) == 0 || QFileInfo(fileName).completeBaseName().compare(query, Qt::CaseInsensitive) == 0;
}

QString encodeMatchIdField(const QString &field)
{
    // ':' is not an unreserved character, so it never appears inside an encoded field.
    return QString::fromLatin1(QUrl::toPercentEncoding(field));
}

}

namespace OCC
{

bool KRunnerFileMatcher::isSearchableQuery(const QString &query)
{
    return query.trimmed().size() >= minimumQueryLength;
}

QList<KRunnerMatch> KRunnerFileMatcher::matchesFromSearchReply(const QJsonDocument &reply,
                                                               const QString &query,
                                                               const QString &accountId,
                                                               const QUrl &accountUrl,
                                                               const QString &category)
{
    const auto trimmedQuery = query.trimmed();
    const auto entries = reply.object().value("ocs"_L1).toObject().value("data"_L1).toObject().value("entries"_L1).toArray();

    QList<KRunnerMatch> matches;
    auto serverRank = 0;
    for (const auto &entryValue : entries) {
        const auto entry = entryValue.toObject();
        const auto fileName = entry.value("title"_L1).toString();
        const auto resourceUrl = QUrl(entry.value("resourceUrl"_L1).toString());
        if (fileName.isEmpty() || resourceUrl.isEmpty()) {
            continue;
        }

        const auto target = Target{
            .accountId = accountId,
            .serverPath = serverPathForEntry(entry),
            .webUrl = resourceUrl.isRelative() ? accountUrl.resolved(resourceUrl) : resourceUrl,
        };
        const auto isFolder = entry.value("icon"_L1).toString() == serverFolderIcon;

        QVariantMap properties{
            {u"category"_s, category},
            {u"urls"_s, QStringList{target.webUrl.toString()}},
        };
        if (const auto subline = entry.value("subline"_L1).toString(); !subline.isEmpty()) {
            properties.insert(u"subtext"_s, subline);
        }

        matches.append(KRunnerMatch{
            .id = matchId(target),
            .text = fileName,
            .iconName = iconName(fileName, isFolder),
            .categoryRelevance = categoryRelevance(fileName, trimmedQuery),
            .relevance = relevance(fileName, trimmedQuery, serverRank++),
            .properties = properties,
        });
    }
    return matches;
}

QString KRunnerFileMatcher::serverPathForEntry(const QJsonObject &entry)
{
    auto path = entry.value("attributes"_L1).toObject().value("path"_L1).toString();
    if (path.isEmpty()) {
        const QUrlQuery resourceQuery(QUrl(entry.value("resourceUrl"_L1).toString()));
        const auto dir = resourceQuery.queryItemValue(u"dir"_s, QUrl::FullyDecoded);
        const auto fileName = resourceQuery.queryItemValue(u"scrollto"_s, QUrl::FullyDecoded);
        if (dir.isEmpty() || fileName.isEmpty()) {
            return {};
        }
        path = dir.endsWith(u'/') ? QString(dir + fileName) : QString(dir + u'/' + fileName);
    }
    return path.startsWith(u'/') ? path : u'/' + path;
}

int KRunnerFileMatcher::categoryRelevance(const QString &fileName, const QString &query)
{
    return isExactName(fileName, query) ? exactCategoryRelevance : partialCategoryRelevance;
}

double KRunnerFileMatcher::relevance(const QString &fileName, const QString &query, int serverRank)
{
    auto tierRelevance = otherMatchRelevance;
    if (isExactName(fileName, query)) {
        tierRelevance = exactNameRelevance;
    } else if (fileName.startsWith(query, Qt::CaseInsensitive)) {
        tierRelevance = namePrefixRelevance;
    } else if (fileName.contains(query, Qt::CaseInsensitive)) {
        tierRelevance = nameSubstringRelevance;
    }
    const auto rankPenalty = std::min(std::max(serverRank, 0) * serverRankRelevanceStep, maximumServerRankPenalty);
    return tierRelevance - rankPenalty;
}

QString KRunnerFileMatcher::iconName(const QString &fileName, bool isFolder)
{
    if (isFolder) {
        return folderIconName;
    }
    return QMimeDatabase().mimeTypeForFile(fileName, QMimeDatabase::MatchExtension).iconName();
}

QString KRunnerFileMatcher::matchId(const Target &target)
{
    return QStringList{
        encodeMatchIdField(target.accountId),
        encodeMatchIdField(target.serverPath),
        encodeMatchIdField(target.webUrl.toString()),
    }
        .join(matchIdSeparator);
}

std::optional<KRunnerFileMatcher::Target> KRunnerFileMatcher::targetFromMatchId(const QString &matchId)
{
    const auto fields = matchId.split(matchIdSeparator);
    if (fields.size() != matchIdFieldCount) {
        return std::nullopt;
    }
    auto target = Target{
        .accountId = QUrl::fromPercentEncoding(fields.at(0).toLatin1()),
        .serverPath = QUrl::fromPercentEncoding(fields.at(1).toLatin1()),
        .webUrl = QUrl(QUrl::fromPercentEncoding(fields.at(2).toLatin1())),
    };
    if (target.accountId.isEmpty() || !target.webUrl.isValid() || target.webUrl.isRelative()) {
        return std::nullopt;
    }
    return target;
}

QUrl KRunnerFileMatcher::urlToOpen(const QString &actionId, const QStringList &localFiles, const QUrl &webUrl)
{
    if (actionId == openInBrowserActionId) {
        return webUrl;
    }
    if (!actionId.isEmpty() && actionId != openContainingFolderActionId) {
        return {};
    }
    if (localFiles.isEmpty()) {
        return webUrl;
    }
    if (actionId == openContainingFolderActionId) {
        return QUrl::fromLocalFile(QFileInfo(localFiles.constFirst()).absolutePath());
    }
    return QUrl::fromLocalFile(localFiles.constFirst());
}

}
