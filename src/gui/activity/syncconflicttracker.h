/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#pragma once

#include "folderreportingstate.h"

#include <QHash>
#include <QObject>

namespace OCC
{

class AccountState;
class ActivityListModel;
class ProgressInfo;
class SyncEngine;

class SyncConflictTracker final : public QObject
{
    Q_OBJECT

public:
    SyncConflictTracker(AccountState &accountState, ActivityListModel &activities);

private:
    void updateFolders();
    void onProgress(const QString &alias, const ProgressInfo &progress);
    void trackSyncCompletion(const QString &alias, SyncEngine &engine);
    void onSyncFinished(const QString &folder, const SyncEngine &engine, bool fullSync, bool inventoryKnown, bool success);
    void updateReport();

    AccountState &_accountState;
    ActivityListModel &_activities;
    QHash<QString, FolderReportingState> _folders;
};

}
