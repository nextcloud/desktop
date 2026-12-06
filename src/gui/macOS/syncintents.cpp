/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncintents.h"

#include "configfile.h"
#include "folder.h"
#include "folderman.h"
#include "systray.h"

#include <QLoggingCategory>

namespace OCC::Mac
{

Q_LOGGING_CATEGORY(lcMacSyncIntents, "nextcloud.gui.macsyncintents", QtInfoMsg)

bool SyncIntents::setSyncPaused(const bool paused, QString *const errorMessage)
{
    const auto systray = Systray::instance();
    if (systray->syncControlState() == Systray::SyncControlState::Unavailable) {
        if (errorMessage) {
            *errorMessage = paused ? tr("There are no sync folders to pause.") : tr("There are no sync folders to resume.");
        }
        return false;
    }

    qCInfo(lcMacSyncIntents) << "Setting all sync folders paused from an App Intent:" << paused;
    ConfigFile().setFoldersPausedByFocus({});
    systray->setSyncIsPaused(paused);
    return true;
}

QString SyncIntents::syncStatus()
{
    const auto folders = FolderMan::instance()->map().values();
    if (folders.isEmpty()) {
        return tr("There are no sync folders configured.");
    }

    auto status = SyncResult::Undefined;
    auto hasUnresolvedConflicts = false;
    ProgressInfo *progress = nullptr;
    FolderMan::trayOverallStatus(folders, &status, &hasUnresolvedConflicts, &progress);
    return FolderMan::trayTooltipStatusString(status, hasUnresolvedConflicts, false, progress);
}

void SyncIntents::setFocusPausesSync(const bool pausesSync)
{
    ConfigFile config;
    auto pausedByFocus = config.foldersPausedByFocus();
    const auto folderMan = FolderMan::instance();

    if (pausesSync) {
        for (const auto folder : folderMan->map()) {
            if (folder->syncPaused()) {
                continue;
            }
            folder->setSyncPaused(true);
            folder->slotTerminateSync();
            pausedByFocus.append(folder->alias());
        }
        qCInfo(lcMacSyncIntents) << "Focus filter paused the sync folders" << pausedByFocus;
        config.setFoldersPausedByFocus(pausedByFocus);
        return;
    }

    for (const auto &alias : std::as_const(pausedByFocus)) {
        if (const auto folder = folderMan->folder(alias)) {
            folder->setSyncPaused(false);
        }
    }
    qCInfo(lcMacSyncIntents) << "Focus filter resumed the sync folders" << pausedByFocus;
    config.setFoldersPausedByFocus({});
}

} // namespace OCC::Mac
