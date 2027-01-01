/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "updatee2eefoldermetadatajob.h"

#include "foldermetadata.h"
#include "networkjobs.h"

#include <QLoggingCategory>

namespace OCC {

Q_LOGGING_CATEGORY(lcUpdateFileDropMetadataJob, "nextcloud.sync.propagator.updatee2eefoldermetadatajob", QtInfoMsg)

}

namespace OCC {

UpdateE2eeFolderMetadataJob::UpdateE2eeFolderMetadataJob(OwncloudPropagator *propagator, const SyncFileItemPtr &item, const QString &encryptedRemotePath)
    : PropagateItemJob(propagator, item)
    , _encryptedRemotePath(Utility::noLeadingSlashPath(propagator->fullRemotePath(encryptedRemotePath)))
{
    Q_ASSERT(propagator->remotePath() == QStringLiteral("/") || _encryptedRemotePath.startsWith(Utility::noLeadingSlashPath(propagator->remotePath())));
}

void UpdateE2eeFolderMetadataJob::start()
{
    Q_ASSERT(_item);
    qCDebug(lcUpdateFileDropMetadataJob) << "Folder is encrypted, let's fetch metadata.";

    SyncJournalFileRecord rec;
    if (!propagator()->_journal->getRootE2eFolderRecord(Utility::fullRemotePathToRemoteSyncRootRelative(_encryptedRemotePath, propagator()->remotePath()), &rec) || !rec.isValid()) {
        qCWarning(lcUpdateFileDropMetadataJob) << "No root encrypted folder record for" << _encryptedRemotePath;
        _item->_instruction = CSYNC_INSTRUCTION_ERROR;
        done(SyncFileItem::NormalError, tr("Failed to update folder metadata."), ErrorCategory::GenericError);
        return;
    }
    _encryptedFolderMetadataHandler.reset(
        new EncryptedFolderMetadataHandler(propagator()->account(), _encryptedRemotePath, propagator()->remotePath() , propagator()->_journal, rec.path()));

    connect(_encryptedFolderMetadataHandler.data(), &EncryptedFolderMetadataHandler::fetchFinished,
            this, &UpdateE2eeFolderMetadataJob::slotFetchMetadataJobFinished);
    _encryptedFolderMetadataHandler->fetchMetadata(EncryptedFolderMetadataHandler::FetchMode::AllowEmptyMetadata);
}

PropagatorJob::JobParallelism UpdateE2eeFolderMetadataJob::parallelism() const
{
    return PropagatorJob::JobParallelism::WaitForFinished;
}

void UpdateE2eeFolderMetadataJob::slotFetchMetadataJobFinished(int httpReturnCode, const QString &message)
{
    if (httpReturnCode != HttpErrorCodeSuccess) {
        finishMetadataUpdate(httpReturnCode, message);
        return;
    }

    SyncJournalFileRecord rec;
    if (!propagator()->_journal->getRootE2eFolderRecord(Utility::fullRemotePathToRemoteSyncRootRelative(_encryptedRemotePath, propagator()->remotePath()), &rec)
        || !rec.isValid()) {
        finishMetadataUpdate(HttpErrorCodeNone, tr("Failed to update folder metadata."));
        return;
    }

    const auto folderMetadata = _encryptedFolderMetadataHandler->folderMetadata();
    if (!folderMetadata || !folderMetadata->isValid() || (!folderMetadata->moveFromFileDropToFiles() && !folderMetadata->encryptedMetadataNeedUpdate())) {
        finishMetadataUpdate(HttpErrorCodeNone, tr("Failed to update folder metadata."));
        return;
    }

    Q_EMIT fileDropMetadataParsedAndAdjusted(folderMetadata.data());
    connect(_encryptedFolderMetadataHandler.data(), &EncryptedFolderMetadataHandler::uploadFinished, this, &UpdateE2eeFolderMetadataJob::finishMetadataUpdate);
    _encryptedFolderMetadataHandler->uploadMetadata();
}

void UpdateE2eeFolderMetadataJob::finishMetadataUpdate(const int httpReturnCode, const QString &message)
{
    if (httpReturnCode != HttpErrorCodeSuccess) {
        qCWarning(lcUpdateFileDropMetadataJob) << "Metadata update failed for" << _encryptedRemotePath << httpReturnCode << message;
        EncryptedFolderMetadataHandler::setItemError(*_item, httpReturnCode);
        _item->_instruction = CSYNC_INSTRUCTION_ERROR;
        done(_item->_status, message, ErrorCategory::GenericError);
        return;
    }

    propagator()->_journal->schedulePathForRemoteDiscovery(_item->_file);
    propagator()->_anotherSyncNeeded = true;
    done(SyncFileItem::Success, {}, ErrorCategory::NoError);
}

}

#include "moc_updatee2eefoldermetadatajob.cpp"