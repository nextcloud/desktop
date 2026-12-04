/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QCoreApplication>
#include <QString>

namespace OCC::Mac
{

/**
 * @brief The sync actions that macOS offers through App Intents: the Shortcuts, Siri and
 * Spotlight actions and the Focus filter.
 *
 * All functions must be called on the GUI thread.
 */
class SyncIntents
{
    Q_DECLARE_TR_FUNCTIONS(OCC::Mac::SyncIntents)

public:
    /**
     * @brief Pauses or resumes all sync folders, like the tray menu does.
     *
     * An explicit pause or resume replaces whatever an active Focus filter did, so the end of
     * that Focus no longer resumes any folder.
     *
     * @param errorMessage Receives a message for the user when there is no folder to act on.
     * @return Whether there was a sync folder to pause or resume.
     */
    static bool setSyncPaused(bool paused, QString *errorMessage);

    /// A short, translated description of the overall sync status, as shown in the tray.
    [[nodiscard]] static QString syncStatus();

    /**
     * @brief Applies the Focus filter setting.
     *
     * With @p pausesSync, pauses every sync folder that is not paused yet and remembers which
     * ones, also across restarts. Without it, resumes only those folders, so folders the user
     * paused keep their state.
     */
    static void setFocusPausesSync(bool pausesSync);
};

} // namespace OCC::Mac
