/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "owncloudlib.h"

#include "common/syncjournalfilerecord.h"

#include <QCoreApplication>
#include <QDateTime>
#include <QLocale>
#include <QString>

namespace OCC
{

/**
 * @brief User-facing texts describing who holds a server file lock (files_lock app).
 *
 * The texts are built from the lock information stored in the sync journal.
 */
class OWNCLOUDSYNC_EXPORT FileLockDescription
{
    Q_DECLARE_TR_FUNCTIONS(OCC::FileLockDescription)

public:
    /**
     * Whether someone or something other than this client's user session holds the lock.
     *
     * App locks (e.g. Nextcloud Office or Text editing sessions) and token locks whose token
     * this client does not know count as held by others, even if the same account took them.
     */
    [[nodiscard]] static bool isLockedByOthers(const SyncJournalFileLockInfo &lockInfo, const QString &currentUserId);

    /**
     * Describes the lock holder and when the lock was taken, e.g. "Anna is editing this file since 10:42".
     *
     * Returns an empty string if the file is not locked.
     */
    [[nodiscard]] static QString
    ownerText(const SyncJournalFileLockInfo &lockInfo, const QString &currentUserId, const QDateTime &now, const QLocale &locale = {});

    /**
     * Describes when the lock expires, e.g. "Lock expires at 11:12".
     *
     * Returns an empty string if the file is not locked, the lock never expires or it has already expired.
     */
    [[nodiscard]] static QString expiryText(const SyncJournalFileLockInfo &lockInfo, const QDateTime &now, const QLocale &locale = {});

    /**
     * Formats \a time as a short time if it is on the same day as \a now, otherwise as a short date and time.
     */
    [[nodiscard]] static QString formatTime(const QDateTime &time, const QDateTime &now, const QLocale &locale);
};

}
