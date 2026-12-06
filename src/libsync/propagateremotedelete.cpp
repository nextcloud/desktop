/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "propagateremotedelete.h"
#include "account.h"
#include "common/asserts.h"
#include "deletejob.h"
#include "owncloudpropagator_p.h"
#include "propagateremotedeleteencrypted.h"
#include "propagateremotedeleteencryptedrootfolder.h"
#include "queueddavmutationjob.h"

#include <QLoggingCategory>

namespace OCC {

Q_LOGGING_CATEGORY(lcPropagateRemoteDelete, "nextcloud.sync.propagator.remotedelete", QtInfoMsg)

void PropagateRemoteDelete::start()
{
    qCInfo(lcPropagateRemoteDelete) << "Start propagate remote delete job for" << _item->_file;
    qCInfo(lcPermanentLog) << "delete" << _item->_file << _item->_discoveryResult;

    if (propagator()->_abortRequested) {
        return;
    }

    if (!_item->_encryptedFileName.isEmpty() || _item->isEncrypted()) {
        if (!_item->_encryptedFileName.isEmpty()) {
            _deleteEncryptedHelper = new PropagateRemoteDeleteEncrypted(propagator(), _item, this);
        } else {
            _deleteEncryptedHelper = new PropagateRemoteDeleteEncryptedRootFolder(propagator(), _item, this);
        }
        connect(_deleteEncryptedHelper, &BasePropagateRemoteDeleteEncrypted::finished, this, [this] (bool success) {
            if (!success) {
                SyncFileItem::Status status = SyncFileItem::NormalError;
                if (_deleteEncryptedHelper->networkError() != QNetworkReply::NoError && _deleteEncryptedHelper->networkError() != QNetworkReply::ContentNotFoundError) {
                    status = classifyError(_deleteEncryptedHelper->networkError(), _item->_httpErrorCode, &propagator()->_anotherSyncNeeded);
                }
                done(status, _deleteEncryptedHelper->errorString(), ErrorCategory::GenericError);
            } else {
                done(SyncFileItem::Success, {}, ErrorCategory::NoError);
            }
        });
        _deleteEncryptedHelper->start();
    } else {
        createDeleteJob(_item->_file);
    }
}

void PropagateRemoteDelete::createDeleteJob(const QString &filename)
{
    Q_ASSERT(propagator());
    auto remoteFilename = filename;
    if (_item->_type == ItemType::ItemTypeVirtualFile) {
        if (const auto vfs = propagator()->syncOptions()._vfs; vfs->mode() == Vfs::Mode::WithSuffix) {
            // These are compile-time constants so no need to recreate each time
            static constexpr auto suffixSize = std::string_view(APPLICATION_DOTVIRTUALFILE_SUFFIX).size();
            remoteFilename.chop(suffixSize);
        }
    }

    qCInfo(lcPropagateRemoteDelete) << "Deleting file, local" << _item->_file << "remote" << remoteFilename << "wantsPermanentDeletion" << (_item->_wantsSpecificActions == SyncFileItem::SynchronizationOptions::WantsPermanentDeletion ? "true" : "false");

    auto headers = QMap<QByteArray, QByteArray>{};
    if (_item->_locked == SyncFileItem::LockStatus::LockedItem) {
        headers[QByteArrayLiteral("If")] = (QLatin1String("<") + propagator()->account()->davUrl().toString() + _item->_file + "> (<opaquelocktoken:" + _item->_lockToken.toUtf8() + ">)").toUtf8();
    }
    const auto source = propagator()->fullRemotePath(remoteFilename);
    propagator()->_activeJobList.append(this);
    if (QueuedDavMutationJob::enabled() && headers.isEmpty() && _item->_wantsSpecificActions != SyncFileItem::SynchronizationOptions::WantsPermanentDeletion) {
        _queuedJob = new QueuedDavMutationJob(propagator()->account(), "DELETE", source, QNetworkRequest(), _item->_fileId, this);
        connect(_queuedJob.data(), &QueuedDavMutationJob::completed, this, [this, source, headers](auto outcome) {
            using Outcome = QueuedDavMutationJob::Outcome;
            if (outcome == Outcome::UseLegacy) {
                startLegacyDelete(source, headers);
                return;
            }
            if (outcome == Outcome::SynchronousResult) {
                onDeleteJobFinished(_queuedJob);
                return;
            }
            propagator()->_activeJobList.removeOne(this);
            _item->_responseTimeStamp = _queuedJob->responseTimestamp();
            _item->_requestId = _queuedJob->requestId();
            if (outcome == Outcome::Rediscover) {
                const auto scheduled = propagator()->_journal->trySchedulePathForRemoteDiscovery(_item->_file.toUtf8());
                _queuedJob->confirmJournalCommit(scheduled && propagator()->_journal->tryCommit(QStringLiteral("rediscover missing DAV receipt")));
                propagator()->_anotherSyncNeeded = true;
                done(SyncFileItem::SoftError, _queuedJob->operationError(), ErrorCategory::GenericError);
                return;
            }
            if (outcome == Outcome::Succeeded) {
                _item->_httpErrorCode = HttpErrorCodeSuccessNoContent;
                finalize();
                return;
            }
            done(outcome == Outcome::Unconfirmed ? SyncFileItem::SoftError : SyncFileItem::NormalError,
                 _queuedJob->operationError(),
                 ErrorCategory::GenericError);
        });
        _queuedJob->start();
        return;
    }
    startLegacyDelete(source, headers);
}

void PropagateRemoteDelete::startLegacyDelete(const QString &source, const QMap<QByteArray, QByteArray> &headers)
{
    _job = new DeleteJob(propagator()->account(), source, headers, this);
    _job->setSkipTrashbin(_item->_wantsSpecificActions == SyncFileItem::SynchronizationOptions::WantsPermanentDeletion);
    connect(_job.data(), &DeleteJob::finishedSignal, this, &PropagateRemoteDelete::slotDeleteJobFinished);
    _job->start();
}

void PropagateRemoteDelete::abort(PropagatorJob::AbortType abortType)
{
    if (_queuedJob) {
        _queuedJob->cancel();
    }
    if (_job && _job->reply()) {
        _job->reply()->abort();
    }

    if (abortType == AbortType::Asynchronous) {
        Q_EMIT abortFinished();
    }
}

void PropagateRemoteDelete::slotDeleteJobFinished()
{
    onDeleteJobFinished(_job);
}

void PropagateRemoteDelete::onDeleteJobFinished(AbstractNetworkJob *job)
{
    propagator()->_activeJobList.removeOne(this);

    ASSERT(job);

    QNetworkReply::NetworkError err = job->reply()->error();
    const int httpStatus = job->reply()->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
    _item->_httpErrorCode = httpStatus;
    _item->_responseTimeStamp = job->responseTimestamp();
    _item->_requestId = job->requestId();

    if (err != QNetworkReply::NoError && err != QNetworkReply::ContentNotFoundError) {
        SyncFileItem::Status status = classifyError(err, _item->_httpErrorCode,
            &propagator()->_anotherSyncNeeded);

        done(status, job->errorString(), errorCategoryFromNetworkError(err));
        return;
    }

    // A 404 reply is also considered a success here: We want to make sure
    // a file is gone from the server. It not being there in the first place
    // is ok. This will happen for files that are in the DB but not on
    // the server or the local file system.
    if (httpStatus != 204 && httpStatus != 404) {
        // Normally we expect "204 No Content"
        // If it is not the case, it might be because of a proxy or gateway intercepting the request, so we must
        // throw an error.
        done(SyncFileItem::NormalError,
             tr("Wrong HTTP code returned by server. Expected 204, but received \"%1 %2\".")
                 .arg(_item->_httpErrorCode)
                 .arg(job->reply()->attribute(QNetworkRequest::HttpReasonPhraseAttribute).toString()),
             ErrorCategory::GenericError);
        return;
    }

    finalize();
}

void PropagateRemoteDelete::finalize()
{
    if (!propagator()->_journal->deleteFileRecord(_item->_originalFile, _item->isDirectory())) {
        qCWarning(lcPropagateRemoteDelete) << "could not delete file from local DB" << _item->_originalFile;
        done(SyncFileItem::NormalError, tr("Could not delete file record %1 from local DB").arg(_item->_originalFile), ErrorCategory::GenericError);
        return;
    }

    const auto committed = propagator()->_journal->tryCommit("Remote Remove");
    if (_queuedJob && !_queuedJob->confirmJournalCommit(committed)) {
        done(SyncFileItem::FatalError, tr("Error writing metadata to the database"), ErrorCategory::GenericError);
        return;
    }

    done(SyncFileItem::Success, {}, ErrorCategory::NoError);
}
}

#include "moc_propagateremotedelete.cpp"
