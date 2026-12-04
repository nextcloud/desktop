/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef AUTODEHYDRATION_H
#define AUTODEHYDRATION_H

#include "common/pinstate.h"
#include "common/result.h"
#include "common/vfs.h"
#include "owncloudlib.h"

#include <QDateTime>
#include <QList>
#include <QString>
#include <QStringList>

#include <chrono>

class QFileInfo;

namespace OCC
{

class SyncJournalDb;

/**
 * @brief Frees up local space by dehydrating virtual files that were not used for a while
 *
 * Files are only marked for dehydration in the journal; the next sync run turns them into
 * placeholders and still refuses files whose content changed in the meantime.
 *
 * @ingroup libsync
 */
namespace AutoDehydration
{

/// The local state of a hydrated file that decides whether it may be dehydrated.
struct FileState {
    /// Path relative to the sync folder, as stored in the journal.
    QString path;
    /// Effective pin state, or nothing if the virtual file system could not tell.
    Optional<PinState> pinState;
    /// Latest moment the file is known to have been read or written locally.
    QDateTime lastUsed;
    /// The file is hydrated and its local size and modification time match the journal.
    bool inSync = false;
    /// The file is locked on the server or opened exclusively by an application.
    bool inUse = false;
};

/**
 * Whether the client itself frees up space for folders using @p mode.
 *
 * Windows dehydrates cloud files API placeholders on its own (Storage Sense).
 */
[[nodiscard]] OWNCLOUDSYNC_EXPORT bool isSupported(Vfs::Mode mode);

/**
 * The latest of the access, metadata change and creation time of a file.
 *
 * The access time alone is not reliable: the client sets it to the server modification time
 * when it writes a downloaded file, and file systems mounted with "noatime" never update it.
 * The metadata change time (Unix) and the creation time (Windows) cannot be set back by the
 * client and are at least the moment the file was hydrated.
 */
[[nodiscard]] OWNCLOUDSYNC_EXPORT QDateTime lastUsed(const QFileInfo &fileInfo);

/**
 * The paths of @p files that may be dehydrated at @p now.
 *
 * A file qualifies only if it is in sync, not in use, its pin state is Unspecified and it
 * was not used for at least @p unusedFor. A non-positive @p unusedFor selects nothing.
 */
[[nodiscard]] OWNCLOUDSYNC_EXPORT QStringList selectFilesToDehydrate(const QList<FileState> &files, const QDateTime &now, std::chrono::days unusedFor);

/// The state of every file the journal records as hydrated in the folder at @p localPath.
[[nodiscard]] OWNCLOUDSYNC_EXPORT QList<FileState> collectHydratedFiles(SyncJournalDb &journal, Vfs &vfs, const QString &localPath);

/**
 * Marks the files that were not used for @p unusedFor for dehydration in the journal.
 *
 * Returns the marked paths; the caller schedules them for local discovery and starts a sync.
 */
[[nodiscard]] OWNCLOUDSYNC_EXPORT QStringList
requestDehydration(SyncJournalDb &journal, Vfs &vfs, const QString &localPath, const QDateTime &now, std::chrono::days unusedFor);

} // namespace AutoDehydration

} // namespace OCC

#endif // AUTODEHYDRATION_H
