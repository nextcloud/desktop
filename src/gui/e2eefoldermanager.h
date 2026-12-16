/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "account.h"
#include "folder.h"

#include <QHash>
#include <QObject>

namespace OCC
{

class AccountState;

/**
 * @brief Restores auto-blacklisted E2EE folders when client-side encryption initializes.
 *
 * Watches accounts in AccountManager and, once ClientSideEncryption is initialized,
 * removes tracked E2EE paths from each folder's selective sync blacklist and schedules
 * synchronization.
 *
 * @ingroup gui
 */
class E2eeFolderManager : public QObject
{
    Q_OBJECT

public:
    explicit E2eeFolderManager(QObject *parent = nullptr);
    ~E2eeFolderManager() override = default;

private Q_SLOTS:
    void slotAccountAdded(OCC::AccountState *accountState);
    void slotAccountRemoved(OCC::AccountState *accountState);
    void slotFolderListChanged(const OCC::Folder::Map &folders);
    void slotE2eeInitializationFinished();

private:
    enum class SyncSchedulingMode {
        OnlyUnblacklistedFolders,
        AlsoScheduleConnectedFolders,
    };

    void connectAccount(const AccountPtr &account);
    void restoreFoldersForAccount(const AccountPtr &account, SyncSchedulingMode schedulingMode);
    void restoreFolder(Folder *folder, SyncSchedulingMode schedulingMode);
    void awaitSyncFinishAndRestore(Folder *folder, SyncSchedulingMode schedulingMode);

    QHash<Folder *, SyncSchedulingMode> _pendingSyncRestorations;
};

} // namespace OCC
