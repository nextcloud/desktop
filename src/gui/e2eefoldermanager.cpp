/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "e2eefoldermanager.h"

#include "accountmanager.h"
#include "accountstate.h"
#include "clientsideencryption.h"
#include "folderman.h"

#include <QLoggingCategory>
#include <QPointer>

namespace OCC
{

Q_LOGGING_CATEGORY(lcE2eeFolderManager, "nextcloud.gui.e2eefoldermanager", QtInfoMsg)

E2eeFolderManager::E2eeFolderManager(QObject *parent)
    : QObject(parent)
{
    const auto accounts = AccountManager::instance()->accounts();
    for (const auto &accountState : accounts) {
        if (accountState) {
            connectAccount(accountState->account());
        }
    }

    connect(AccountManager::instance(), &AccountManager::accountAdded, this, &E2eeFolderManager::slotAccountAdded);
    connect(AccountManager::instance(), &AccountManager::accountRemoved, this, &E2eeFolderManager::slotAccountRemoved);

    if (const auto folderMan = FolderMan::instance()) {
        connect(folderMan, &FolderMan::folderListChanged, this, &E2eeFolderManager::slotFolderListChanged);
    }
}

void E2eeFolderManager::slotAccountAdded(AccountState *accountState)
{
    if (accountState) {
        connectAccount(accountState->account());
    }
}

void E2eeFolderManager::slotAccountRemoved(AccountState *accountState)
{
    if (accountState && accountState->account() && accountState->account()->e2e()) {
        disconnect(accountState->account()->e2e(), nullptr, this, nullptr);
    }
}

void E2eeFolderManager::slotFolderListChanged(const Folder::Map &folders)
{
    for (const auto folder : folders) {
        if (!folder || !folder->accountState()) {
            continue;
        }
        const auto account = folder->accountState()->account();
        if (account && account->e2e() && account->e2e()->isInitialized()) {
            restoreFolder(folder, SyncSchedulingMode::OnlyUnblacklistedFolders);
        }
    }
}

void E2eeFolderManager::connectAccount(const AccountPtr &account)
{
    if (!account || !account->e2e()) {
        return;
    }

    connect(account->e2e(), &ClientSideEncryption::initializationFinished, this, &E2eeFolderManager::slotE2eeInitializationFinished, Qt::UniqueConnection);

    if (account->e2e()->isInitialized()) {
        restoreFoldersForAccount(account, SyncSchedulingMode::OnlyUnblacklistedFolders);
    }
}

void E2eeFolderManager::slotE2eeInitializationFinished()
{
    const auto *const e2e = qobject_cast<ClientSideEncryption *>(sender());
    if (!e2e) {
        qCWarning(lcE2eeFolderManager) << "slotE2eeInitializationFinished called with unexpected sender";
        return;
    }

    const auto accounts = AccountManager::instance()->accounts();
    for (const auto &accountState : accounts) {
        if (accountState && accountState->account() && accountState->account()->e2e() == e2e) {
            restoreFoldersForAccount(accountState->account(), SyncSchedulingMode::AlsoScheduleConnectedFolders);
            break;
        }
    }
}

void E2eeFolderManager::restoreFoldersForAccount(const AccountPtr &account, const SyncSchedulingMode schedulingMode)
{
    if (!account || !account->e2e() || !account->e2e()->isInitialized()) {
        return;
    }

    const auto folderMan = FolderMan::instance();
    if (!folderMan) {
        return;
    }

    const auto folders = folderMan->map();
    for (const auto folder : folders) {
        if (folder && folder->accountState() && folder->accountState()->account() == account) {
            restoreFolder(folder, schedulingMode);
        }
    }
}

void E2eeFolderManager::restoreFolder(Folder *folder, const SyncSchedulingMode schedulingMode)
{
    if (!folder || !folder->accountState()) {
        return;
    }

    const auto account = folder->accountState()->account();
    if (!account || !account->e2e() || !account->e2e()->isInitialized()) {
        return;
    }

    auto ok = false;
    const auto pathsToRestore = folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok);
    if (!ok) {
        return;
    }

    if (!pathsToRestore.isEmpty()) {
        auto blackList = folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok);
        if (!ok) {
            return;
        }

        const auto originalSize = blackList.size();
        for (const auto &path : pathsToRestore) {
            blackList.removeAll(path);
        }

        if (blackList.size() != originalSize) {
            if (folder->isSyncRunning()) {
                qCDebug(lcE2eeFolderManager) << "Terminating active sync before restoring E2EE folders in" << folder->alias();
                awaitSyncFinishAndRestore(folder, schedulingMode);
                folder->slotTerminateSync();
                return;
            }

            folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, blackList);
            folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {});
            for (const auto &path : pathsToRestore) {
                folder->journalDb()->schedulePathForRemoteDiscovery(path);
                folder->schedulePathForLocalDiscovery(path);
            }
            if (const auto folderMan = FolderMan::instance()) {
                folderMan->scheduleFolder(folder);
            }
            return;
        }

        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {});
    }

    if (schedulingMode == SyncSchedulingMode::AlsoScheduleConnectedFolders && folder->canSync()) {
        if (folder->isSyncRunning()) {
            awaitSyncFinishAndRestore(folder, schedulingMode);
        } else if (const auto folderMan = FolderMan::instance()) {
            folderMan->scheduleFolder(folder);
        }
    }
}

void E2eeFolderManager::awaitSyncFinishAndRestore(Folder *folder, const SyncSchedulingMode schedulingMode)
{
    if (!folder) {
        return;
    }

    const auto existingIt = _pendingSyncRestorations.find(folder);
    if (existingIt != _pendingSyncRestorations.end()) {
        if (schedulingMode == SyncSchedulingMode::AlsoScheduleConnectedFolders) {
            existingIt.value() = SyncSchedulingMode::AlsoScheduleConnectedFolders;
        }
        return;
    }

    _pendingSyncRestorations.insert(folder, schedulingMode);
    connect(
        folder,
        &QObject::destroyed,
        this,
        [this, folder]() {
            _pendingSyncRestorations.remove(folder);
        },
        Qt::SingleShotConnection);

    connect(
        folder,
        &Folder::syncFinished,
        this,
        [this, folderPtr = QPointer<Folder>{folder}]() {
            const auto mode = _pendingSyncRestorations.take(folderPtr.data());
            if (folderPtr) {
                restoreFolder(folderPtr.data(), mode);
            }
        },
        Qt::SingleShotConnection);
}

} // namespace OCC
