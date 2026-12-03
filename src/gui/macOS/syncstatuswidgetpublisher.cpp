/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncstatuswidgetpublisher.h"

#include "accountmanager.h"
#include "accountstate.h"
#include "folder.h"
#include "folderman.h"
#include "progressdispatcher.h"
#include "syncengine.h"
#include "systray.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "macOS/fileprovider.h"
#include "macOS/fileproviderservice.h"
#include "macOS/fileprovidersettingscontroller.h"
#endif

#include <QDateTime>
#include <QDir>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QLoggingCategory>
#include <QSaveFile>

#include <algorithm>

namespace OCC::Mac
{

Q_LOGGING_CATEGORY(lcMacSyncStatusWidget, "nextcloud.gui.macos.syncstatuswidget", QtInfoMsg)

namespace
{

// Raw values of SyncState in SyncStatusWidgetKit.
const auto upToDateState = QStringLiteral("upToDate");
const auto pausedState = QStringLiteral("paused");
const auto syncingState = QStringLiteral("syncing");
const auto offlineState = QStringLiteral("offline");
const auto errorState = QStringLiteral("error");

QList<Folder *> foldersOfAccount(const AccountState &accountState)
{
    auto folders = FolderMan::instance()->map().values();
    folders.removeIf([&accountState](const Folder *folder) {
        return folder->accountState() != &accountState;
    });
    return folders;
}

}

SyncStatusWidgetPublisher::SyncStatusWidgetPublisher(const QString &snapshotPath,
                                                     ReloadWidgets reloadWidgets,
                                                     std::chrono::milliseconds coalesceDelay,
                                                     std::chrono::milliseconds minimumInterval,
                                                     QObject *parent)
    : QObject(parent)
    , _snapshotPath(snapshotPath)
    , _reloadWidgets(std::move(reloadWidgets))
    , _coalesceDelay(coalesceDelay)
    , _minimumInterval(minimumInterval)
{
    _publishTimer.setSingleShot(true);
    connect(&_publishTimer, &QTimer::timeout, this, &SyncStatusWidgetPublisher::publishNow);

    const auto folderMan = FolderMan::instance();
    connect(folderMan, &FolderMan::folderSyncStateChange, this, &SyncStatusWidgetPublisher::schedulePublish);
    connect(folderMan, &FolderMan::folderListChanged, this, &SyncStatusWidgetPublisher::schedulePublish);
    connect(ProgressDispatcher::instance(), &ProgressDispatcher::progressInfo, this, &SyncStatusWidgetPublisher::schedulePublish);

    const auto accountManager = AccountManager::instance();
    connect(accountManager, &AccountManager::accountAdded, this, [this](const AccountState *accountState) {
        connectAccount(accountState);
        schedulePublish();
    });
    connect(accountManager, &AccountManager::accountRemoved, this, &SyncStatusWidgetPublisher::schedulePublish);
    for (const auto &accountState : accountManager->accounts()) {
        connectAccount(accountState.data());
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    connect(FileProvider::instance()->service(), &FileProviderService::syncStateChanged, this, &SyncStatusWidgetPublisher::schedulePublish);
#endif

    schedulePublish();
}

QJsonObject SyncStatusWidgetPublisher::snapshot(bool clientRunning)
{
    QJsonArray accounts;
    for (const auto &accountState : AccountManager::instance()->accounts()) {
        accounts.append(accountStatus(*accountState));
    }

    const auto syncControlState = Systray::instance()->syncControlState();

    return {
        {QStringLiteral("version"), snapshotVersion},
        {QStringLiteral("clientRunning"), clientRunning},
        {QStringLiteral("canPause"), syncControlState != Systray::SyncControlState::Unavailable},
        {QStringLiteral("allPaused"), syncControlState == Systray::SyncControlState::Resume},
        {QStringLiteral("accounts"), accounts},
    };
}

QJsonObject SyncStatusWidgetPublisher::accountStatus(const AccountState &accountState)
{
    const auto account = accountState.account();
    auto state = upToDateState;
    qint64 pendingFiles = 0;
    QDateTime lastSyncTime;

    if (!accountState.isConnected()) {
        state = offlineState;
    } else {
        const auto folders = foldersOfAccount(accountState);
        auto failed = false;
        auto syncing = false;
        auto allPaused = !folders.isEmpty();

        for (const auto folder : folders) {
            if (folder->syncPaused()) {
                continue;
            }
            allPaused = false;

            const auto &syncResult = folder->syncResult();
            switch (syncResult.status()) {
            case SyncResult::Error:
            case SyncResult::SetupError:
                failed = true;
                break;
            case SyncResult::SyncPrepare:
            case SyncResult::SyncRunning:
                syncing = true;
                pendingFiles += folder->syncEngine().progressInfo()->totalFiles();
                break;
            case SyncResult::Success:
            case SyncResult::Problem:
                lastSyncTime = std::max(lastSyncTime, syncResult.syncTime());
                break;
            case SyncResult::Undefined:
            case SyncResult::NotYetStarted:
            case SyncResult::SyncAbortRequested:
            case SyncResult::Paused:
                break;
            }
        }

#ifdef BUILD_FILE_PROVIDER_MODULE
        if (FileProviderSettingsController::instance()->vfsEnabledForAccount(account->userIdAtHostWithPort())) {
            switch (FileProvider::instance()->service()->latestReceivedSyncStatusForAccount(account)) {
            case SyncResult::Error:
            case SyncResult::SetupError:
                failed = true;
                break;
            case SyncResult::SyncPrepare:
            case SyncResult::SyncRunning:
                syncing = true;
                break;
            default:
                break;
            }
        }
#endif

        if (failed) {
            state = errorState;
        } else if (syncing) {
            state = syncingState;
        } else if (allPaused) {
            state = pausedState;
        }
    }

    QJsonObject status{
        {QStringLiteral("id"), account->id()},
        {QStringLiteral("displayName"), account->displayName()},
        {QStringLiteral("state"), state},
        {QStringLiteral("pendingFiles"), pendingFiles},
    };
    if (state == upToDateState && lastSyncTime.isValid()) {
        status.insert(QStringLiteral("lastSyncTime"), lastSyncTime.toUTC().toString(Qt::ISODate));
    }
    return status;
}

void SyncStatusWidgetPublisher::publishNow()
{
    _publishTimer.stop();
    if (_clientStopped) {
        return;
    }

    publish(snapshot(true));
}

void SyncStatusWidgetPublisher::publishClientStopped()
{
    _publishTimer.stop();
    _clientStopped = true;
    publish(snapshot(false));
}

void SyncStatusWidgetPublisher::applyCommand(SyncStatusWidgetCommandObserver::Command command)
{
    Systray::instance()->setSyncIsPaused(command == SyncStatusWidgetCommandObserver::Command::Pause);
    publishNow();
}

void SyncStatusWidgetPublisher::connectAccount(const AccountState *accountState)
{
    connect(accountState, &AccountState::stateChanged, this, &SyncStatusWidgetPublisher::schedulePublish);
}

void SyncStatusWidgetPublisher::schedulePublish()
{
    if (_clientStopped || _publishTimer.isActive()) {
        return;
    }

    auto delay = _coalesceDelay;
    if (_sinceLastPublish.isValid()) {
        delay = std::max(delay, _minimumInterval - std::chrono::milliseconds(_sinceLastPublish.elapsed()));
    }
    _publishTimer.start(delay);
}

void SyncStatusWidgetPublisher::publish(const QJsonObject &snapshot)
{
    const auto json = QJsonDocument(snapshot).toJson(QJsonDocument::Compact);
    if (json == _lastPublished) {
        return;
    }

    if (!QDir().mkpath(QFileInfo(_snapshotPath).absolutePath())) {
        qCWarning(lcMacSyncStatusWidget) << "Could not create the directory for" << _snapshotPath;
        return;
    }

    QSaveFile file(_snapshotPath);
    if (!file.open(QIODevice::WriteOnly) || file.write(json) != json.size() || !file.commit()) {
        qCWarning(lcMacSyncStatusWidget) << "Could not write the sync status to" << _snapshotPath << file.errorString();
        return;
    }

    _lastPublished = json;
    _sinceLastPublish.start();
    _reloadWidgets();
}

} // namespace OCC::Mac
