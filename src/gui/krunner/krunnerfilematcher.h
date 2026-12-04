/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "krunnermatch.h"

#include <QJsonDocument>
#include <QJsonObject>
#include <QLatin1StringView>
#include <QList>
#include <QStringList>
#include <QUrl>

#include <optional>

namespace OCC
{

/**
 * @brief Maps results of the server's unified search "files" provider to KRunner matches
 * and decides what a selected match opens.
 *
 * The functions are stateless so that the D-Bus service stays a thin adapter.
 */
class KRunnerFileMatcher
{
public:
    /** @brief Queries shorter than this are not sent to the server. */
    static constexpr auto minimumQueryLength = 3;

    /** @brief KRunner category relevance for a file whose name equals the query (KF5: ExactMatch). */
    static constexpr auto exactCategoryRelevance = 100;
    /** @brief KRunner category relevance for any other file (KF5: PossibleMatch). */
    static constexpr auto partialCategoryRelevance = 30;

    static constexpr auto openContainingFolderActionId = QLatin1StringView("openContainingFolder");
    static constexpr auto openInBrowserActionId = QLatin1StringView("openInBrowser");

    /** @brief The server file a match refers to. */
    struct Target {
        QString accountId;
        /** @brief Path relative to the user's root folder, starting with '/'. Empty if the server did not report it. */
        QString serverPath;
        QUrl webUrl;
    };

    [[nodiscard]] static bool isSearchableQuery(const QString &query);

    /**
     * @brief Converts an OCS reply of /ocs/v2.php/search/providers/files/search into matches.
     * @param category shown by KRunner as the group heading of the matches
     */
    [[nodiscard]] static QList<KRunnerMatch>
    matchesFromSearchReply(const QJsonDocument &reply, const QString &query, const QString &accountId, const QUrl &accountUrl, const QString &category);

    /**
     * @brief Returns the server path of a search entry.
     *
     * Uses the "path" attribute and falls back to the "dir" and "scrollto" query items of the
     * resource URL, which is all that servers without entry attributes report.
     */
    [[nodiscard]] static QString serverPathForEntry(const QJsonObject &entry);

    [[nodiscard]] static int categoryRelevance(const QString &fileName, const QString &query);

    /**
     * @brief Ranks a file name against the query: exact name, name prefix, name substring, other.
     * @param serverRank position of the entry in the server reply; earlier entries rank higher within a tier
     */
    [[nodiscard]] static double relevance(const QString &fileName, const QString &query, int serverRank);

    [[nodiscard]] static QString iconName(const QString &fileName, bool isFolder);

    [[nodiscard]] static QString matchId(const Target &target);
    [[nodiscard]] static std::optional<Target> targetFromMatchId(const QString &matchId);

    /**
     * @brief Returns what a KRunner action opens.
     * @param actionId empty for the default action, otherwise one of the action ids above
     * @param localFiles existing local copies or placeholders of the file, best candidate first
     * @return the local file or its folder if a local copy exists, otherwise the web URL;
     *         an invalid URL for an unknown action
     */
    [[nodiscard]] static QUrl urlToOpen(const QString &actionId, const QStringList &localFiles, const QUrl &webUrl);
};

}
