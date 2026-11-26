/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QDir>
#include <QRegularExpression>
#include <QString>
#include <QStringList>

#include <algorithm>

namespace OCC
{

class NavigationPaneEntryPolicy
{
public:
    /**
     * @brief Whether an entry without "ApplicationName" was created by an earlier client for one of the current folders.
     *
     * The entry icon must be the client executable, so entries the user or other software created are kept.
     */
    [[nodiscard]] static bool
    isLegacyEntryOfFolder(const QString &targetFolderPath, const QString &iconPath, const QString &executableFileName, const QStringList &folderPaths)
    {
        if (targetFolderPath.isEmpty() || executableFileName.isEmpty() || iconFileName(iconPath).compare(executableFileName, Qt::CaseInsensitive) != 0) {
            return false;
        }

        const auto target = normalizedPath(targetFolderPath);
        return std::ranges::any_of(folderPaths, [&target](const auto &folderPath) {
            return normalizedPath(folderPath).compare(target, Qt::CaseInsensitive) == 0;
        });
    }

private:
    [[nodiscard]] static QString normalizedPath(const QString &path)
    {
        return QDir::cleanPath(QDir::fromNativeSeparators(path));
    }

    // "C:\App\app.exe",0 -> app.exe
    [[nodiscard]] static QString iconFileName(const QString &iconLocation)
    {
        static const QRegularExpression iconLocationRegex(QStringLiteral("^\"?([^\"]*?)\"?(?:,\\s*-?\\d+)?$"));
        const auto path = QDir::fromNativeSeparators(iconLocationRegex.match(iconLocation.trimmed()).captured(1));
        return path.mid(path.lastIndexOf(QLatin1Char('/')) + 1);
    }
};

} // namespace OCC
