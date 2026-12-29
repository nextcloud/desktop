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
            onSyncFinished(folder, *engine, fullSync, inventoryKnown, success);
        },
        Qt::SingleShotConnection);
}

void SyncConflictTracker::onSyncFinished(const QString &folder, const SyncEngine &engine, bool fullSync, bool inventoryKnown, bool success)
{
    const auto state = _folders.find(folder);
    if (state == _folders.end()) {
        return;
    }

    // A completed sync can report failure because of the conflicts themselves.
    const auto folderConflict = [&folder](const auto &activity) {
        return activity._folder == folder && SyncFileItem::isConflictStatus(activity._syncFileItemStatus);
    };
    const auto completed = success || (engine.progressInfo()->status() == ProgressInfo::Done && std::ranges::any_of(_activities.errorsList(), folderConflict));
    state->inventoryKnown = inventoryKnown && completed;
    if (!success || engine.isAnotherSyncNeeded() != NoFollowUpSync) {
        state->lastSuccessfulFullSync = 0;
    } else if (fullSync) {
        state->lastSuccessfulFullSync = QDateTime::currentMSecsSinceEpoch();
    }
    updateReport();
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
    _accountState.account()->setSyncConflictReport(std::nullopt, 0);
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
        if (_folders.contains(activity._folder) && SyncFileItem::isConflictStatus(activity._syncFileItemStatus)) {
            ++count;
            oldest = std::min(oldest, activity._dateTime.toMSecsSinceEpoch());
        }
    }
    const auto conflicts = count == 0 ? QVariantMap{} : QVariantMap{{u"count"_s, count}, {u"oldest"_s, oldest}};
    const auto recovered = errors.isEmpty() && serverErrorsResolvedAt > 0;
    _accountState.account()->setSyncConflictReport(conflicts, recovered ? std::optional{serverErrorsResolvedAt} : std::nullopt);
}

}
