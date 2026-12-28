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
    SyncConflictTracker(AccountState &accountState, const ActivityListModel &activities);

private:
    void updateFolders();
    void onProgress(const QString &alias, const ProgressInfo &progress);
    void trackSyncCompletion(const QString &alias, SyncEngine &engine);
    void updateReport();

    AccountState &_accountState;
    const ActivityListModel &_activities;
    QHash<QString, FolderReportingState> _folders;
};

}
