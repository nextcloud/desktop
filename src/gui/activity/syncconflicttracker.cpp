/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncconflicttracker.h"

#include "account.h"
#include "accountstate.h"
#include "activitylistmodel.h"
#include "folderman.h"
#include "progressdispatcher.h"
#include "syncengine.h"

#include <algorithm>
#include <limits>
#include <utility>

namespace OCC
{
using namespace Qt::StringLiterals;

static bool isConflict(const SyncFileItem::Status status)
{
    switch (status) {
    case SyncFileItem::Conflict:
    case SyncFileItem::FileNameClash:
    case SyncFileItem::FileNameInvalid:
    case SyncFileItem::FileNameInvalidOnServer:
        return true;
    default:
        return false;
    }
}

SyncConflictTracker::SyncConflictTracker(AccountState &accountState, ActivityListModel &activities)
    : _accountState(accountState)
    , _activities(activities)
{
    _accountState.account()->setSyncConflictReport(std::nullopt);
    updateFolders();
    connect(FolderMan::instance(), &FolderMan::folderListChanged, this, &SyncConflictTracker::updateFolders);
    connect(ProgressDispatcher::instance(), &ProgressDispatcher::progressInfo, this, &SyncConflictTracker::onProgress);
}

void SyncConflictTracker::onProgress(const QString &alias, const ProgressInfo &progress)
{
    if (progress.status() == ProgressInfo::Starting) {
        const auto *folder = FolderMan::instance()->folder(alias);
        if (folder && folder->accountState() == &_accountState) {
            trackSyncCompletion(alias, folder->syncEngine());
        }
    } else if (progress.status() == ProgressInfo::Reconcile && _folders.contains(alias)) {
        _folders[alias].inventoryKnown = false;
        _accountState.account()->setSyncConflictReport(std::nullopt);
    }
}

void SyncConflictTracker::trackSyncCompletion(const QString &folder, SyncEngine &engine)
{
    const auto fullSync = engine.lastLocalDiscoveryStyle() == LocalDiscoveryStyle::FilesystemOnly && !engine.singleItemDiscoveryOptions().isValid();
    const auto inventoryKnown = _folders[folder].inventoryKnown || fullSync;
    connect(
        &engine,
        &SyncEngine::finished,
        this,
        [this, folder, inventoryKnown, fullSync, engine = &engine](bool success) {
            // Conflicts themselves can make finished(false); only an empty inventory needs success.
            const auto hasConflicts = std::ranges::any_of(_activities.errorsList(), [&folder](const auto &activity) {
                return activity._folder == folder && isConflict(activity._syncFileItemStatus);
            });
            const auto completedWithConflicts = engine->progressInfo()->status() == ProgressInfo::Done && hasConflicts;
            const auto it = _folders.find(folder);
            if (it == _folders.end()) {
                return;
            }
            it->inventoryKnown = inventoryKnown && (success || completedWithConflicts);
            if (!success || engine->isAnotherSyncNeeded() != NoFollowUpSync) {
                it->lastSuccessfulFullSync = 0;
            } else if (fullSync) {
                it->lastSuccessfulFullSync = QDateTime::currentMSecsSinceEpoch();
            }
            updateReport();
        },
        Qt::SingleShotConnection);
}

void SyncConflictTracker::updateFolders()
{
    auto states = QHash<QString, FolderReportingState>{};
    for (const auto *folder : FolderMan::instance()->map()) {
        if (folder->accountState() == &_accountState) {
            states.insert(folder->alias(), _folders.value(folder->alias()));
        }
    }
    if (states == _folders) {
        return;
    }
    auto obsoleteErrors = ActivityList{};
    for (const auto &activity : _activities.errorsList()) {
        const auto syncError = activity._type == Activity::SyncFileItemType || activity._type == Activity::SyncResultType;
        if (syncError && _folders.contains(activity._folder) && !states.contains(activity._folder)) {
            obsoleteErrors.append(activity);
        }
    }
    _folders = std::move(states);
    _accountState.account()->setServerErrorsResolvedAt(0);
    _accountState.account()->setSyncConflictReport(std::nullopt);
    _activities.removeActivitiesFromActivityList(obsoleteErrors);
    updateReport();
}

void SyncConflictTracker::updateReport()
{
    if (_folders.isEmpty()) {
        return;
    }
    auto serverErrorsResolvedAt = std::numeric_limits<quint64>::max();
    const auto &folders = FolderMan::instance()->map();
    for (const auto &[alias, state] : std::as_const(_folders).asKeyValueRange()) {
        const auto *folder = folders.value(alias);
        if (!state.inventoryKnown || !folder || folder->syncEngine().isSyncRunning()) {
            return;
        }
        serverErrorsResolvedAt = std::min(serverErrorsResolvedAt, state.lastSuccessfulFullSync);
    }

    const auto &errors = _activities.errorsList();
    auto count = 0;
    auto oldest = std::numeric_limits<qint64>::max();
    for (const auto &activity : errors) {
        if (_folders.contains(activity._folder) && isConflict(activity._syncFileItemStatus)) {
            ++count;
            oldest = std::min(oldest, activity._dateTime.toMSecsSinceEpoch());
        }
    }
    if (errors.isEmpty() && serverErrorsResolvedAt > 0) {
        _accountState.account()->setServerErrorsResolvedAt(serverErrorsResolvedAt);
    }
    // Publishing the inventory also retires events covered by this recovery.
    _accountState.account()->setSyncConflictReport(count == 0 ? QVariantMap{} : QVariantMap{{u"count"_s, count}, {u"oldest"_s, oldest}});
}

}
