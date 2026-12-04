/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "autodehydration.h"

#include "common/filesystembase.h"
#include "common/syncjournaldb.h"
#include "common/syncjournalfilerecord.h"
#include "filesystem.h"

#include <QDir>
#include <QFileInfo>
#include <QLoggingCategory>

#include <algorithm>

Q_LOGGING_CATEGORY(lcAutoDehydration, "nextcloud.sync.autodehydration", QtInfoMsg)

namespace OCC::AutoDehydration
{

namespace
{

struct HydratedRecord {
    QString path;
    qint64 fileSize = 0;
    qint64 modtime = 0;
    bool locked = false;
};

}

bool isSupported(Vfs::Mode mode)
{
    switch (mode) {
    case Vfs::WithSuffix:
    case Vfs::XAttr:
    case Vfs::OpenVFS:
        return true;
    case Vfs::Off:
    case Vfs::WindowsCfApi:
        return false;
    }
    return false;
}

QDateTime lastUsed(const QFileInfo &fileInfo)
{
    const auto times = {fileInfo.lastRead(), fileInfo.metadataChangeTime(), fileInfo.birthTime()};
    QDateTime latest;
    for (const auto &time : times) {
        if (time.isValid() && (!latest.isValid() || time > latest)) {
            latest = time;
        }
    }
    return latest;
}

QStringList selectFilesToDehydrate(const QList<FileState> &files, const QDateTime &now, std::chrono::days unusedFor)
{
    QStringList result;
    if (unusedFor <= std::chrono::days::zero()) {
        return result;
    }

    for (const auto &file : files) {
        const auto unused = file.lastUsed.isValid() && file.lastUsed.addDays(unusedFor.count()) <= now;
        if (file.inSync && !file.inUse && file.pinState && *file.pinState == PinState::Unspecified && unused) {
            result.append(file.path);
        }
    }
    return result;
}

QList<FileState> collectHydratedFiles(SyncJournalDb &journal, Vfs &vfs, const QString &localPath)
{
    // The journal is locked while it calls back, so pin states, which the suffix plugin keeps
    // in the journal too, are read only after the query.
    QList<HydratedRecord> records;
    const auto queried = journal.getFilesBelowPath({}, [&records](const SyncJournalFileRecord &record) {
        if (record._type == ItemTypeFile) {
            records.append({record.path(), record._fileSize, record._modtime, record._lockstate._locked});
        }
    });
    if (!queried) {
        qCWarning(lcAutoDehydration) << "Could not read the hydrated files from the journal of" << localPath;
        return {};
    }

    const QDir folder(localPath);
    QList<FileState> files;
    files.reserve(records.size());
    for (const auto &record : std::as_const(records)) {
        const auto absolutePath = folder.filePath(record.path);
        const QFileInfo fileInfo(absolutePath);
        if (!fileInfo.isFile() || fileInfo.isSymLink()) {
            continue;
        }

        files.append({
            record.path,
            vfs.pinState(record.path),
            lastUsed(fileInfo),
            !FileSystem::fileChanged(absolutePath, record.fileSize, record.modtime),
            record.locked || FileSystem::isFileLocked(absolutePath, FileSystem::LockMode::Exclusive),
        });
    }
    return files;
}

QStringList requestDehydration(SyncJournalDb &journal, Vfs &vfs, const QString &localPath, const QDateTime &now, std::chrono::days unusedFor)
{
    if (unusedFor <= std::chrono::days::zero()) {
        return {};
    }

    QStringList marked;
    const auto candidates = selectFilesToDehydrate(collectHydratedFiles(journal, vfs, localPath), now, unusedFor);
    for (const auto &path : candidates) {
        SyncJournalFileRecord record;
        if (!journal.getFileRecord(path, &record) || !record.isValid() || record._type != ItemTypeFile) {
            continue;
        }

        record._type = ItemTypeVirtualFileDehydration;
        if (const auto result = journal.setFileRecord(record); !result) {
            qCWarning(lcAutoDehydration) << "Could not mark" << path << "for dehydration:" << result.error();
            continue;
        }
        marked.append(path);
    }
    return marked;
}

} // namespace OCC::AutoDehydration
