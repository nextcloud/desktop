/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "filelockdescription.h"

#include "common/syncitemenums.h"

namespace OCC
{

using LockOwnerType = SyncFileItemEnums::LockOwnerType;

bool FileLockDescription::isLockedByOthers(const SyncJournalFileLockInfo &lockInfo, const QString &currentUserId)
{
    if (!lockInfo._locked) {
        return false;
    }

    switch (static_cast<LockOwnerType>(lockInfo._lockOwnerType)) {
    case LockOwnerType::UserLock:
        return lockInfo._lockOwnerId != currentUserId;
    case LockOwnerType::TokenLock:
        return lockInfo._lockOwnerId != currentUserId || lockInfo._lockToken.isEmpty();
    case LockOwnerType::AppLock:
        break;
    }
    return true;
}

QString FileLockDescription::ownerText(const SyncJournalFileLockInfo &lockInfo, const QString &currentUserId, const QDateTime &now, const QLocale &locale)
{
    if (!lockInfo._locked) {
        return {};
    }

    const auto hasLockTime = lockInfo._lockTime > 0;
    const auto since = hasLockTime ? formatTime(QDateTime::fromSecsSinceEpoch(lockInfo._lockTime), now, locale) : QString{};

    if (!isLockedByOthers(lockInfo, currentUserId)) {
        //: %1 is the time the lock was taken, e.g. "10:42" or "12/3/26 10:42 AM"
        return hasLockTime ? tr("Locked by you since %1").arg(since) : tr("Locked by you");
    }

    const auto lockOwnerType = static_cast<LockOwnerType>(lockInfo._lockOwnerType);

    if (lockOwnerType == LockOwnerType::AppLock) {
        const auto appName = lockInfo._lockOwnerDisplayName.isEmpty() ? lockInfo._lockEditorApp : lockInfo._lockOwnerDisplayName;
        if (!appName.isEmpty()) {
            return hasLockTime
                //: %1 is the name of the web app editing the file, e.g. "Nextcloud Office" or "Text"; %2 is the time it started, e.g. "10:42"
                ? tr("Being edited in %1 since %2").arg(appName, since)
                //: %1 is the name of the web app editing the file, e.g. "Nextcloud Office" or "Text"
                : tr("Being edited in %1").arg(appName);
        }
    } else {
        const auto ownerName = lockInfo._lockOwnerDisplayName.isEmpty() ? lockInfo._lockOwnerId : lockInfo._lockOwnerDisplayName;
        if (!ownerName.isEmpty()) {
            if (lockOwnerType == LockOwnerType::TokenLock) {
                return hasLockTime
                    //: %1 is the display name of the person editing the file, e.g. "Anna (Desktop client)"; %2 is the time they started, e.g. "10:42"
                    ? tr("%1 is editing this file since %2").arg(ownerName, since)
                    //: %1 is the display name of the person editing the file, e.g. "Anna (Desktop client)"
                    : tr("%1 is editing this file").arg(ownerName);
            }
            return hasLockTime
                //: %1 is the display name of the person who locked the file, e.g. "Anna"; %2 is the time the lock was taken, e.g. "10:42"
                ? tr("Locked by %1 since %2").arg(ownerName, since)
                //: %1 is the display name of the person who locked the file, e.g. "Anna"
                : tr("Locked by %1").arg(ownerName);
        }
    }

    //: %1 is the time the lock was taken, e.g. "10:42" or "12/3/26 10:42 AM"
    return hasLockTime ? tr("Locked since %1").arg(since) : tr("Locked");
}

QString FileLockDescription::expiryText(const SyncJournalFileLockInfo &lockInfo, const QDateTime &now)
{
    if (!lockInfo._locked || lockInfo._lockTimeout <= 0) {
        return {};
    }

    const auto expiry = QDateTime::fromSecsSinceEpoch(lockInfo._lockTime + lockInfo._lockTimeout);
    if (expiry <= now) {
        return {};
    }

    constexpr auto secondsPerMinute = 60;
    const auto minutes = static_cast<int>(now.secsTo(expiry) / secondsPerMinute);
    //: %1 is the number of whole minutes remaining before the file lock expires.
    return QCoreApplication::translate("OCC::SocketApi", "Expires in %1 minutes", "remaining time before lock expires", minutes).arg(minutes);
}

QString FileLockDescription::formatTime(const QDateTime &time, const QDateTime &now, const QLocale &locale)
{
    const auto localTime = time.toLocalTime();
    if (localTime.date() == now.toLocalTime().date()) {
        return locale.toString(localTime.time(), QLocale::ShortFormat);
    }
    return locale.toString(localTime, QLocale::ShortFormat);
}

}
