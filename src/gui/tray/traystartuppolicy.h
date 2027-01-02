/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QList>
#include <QString>
#include <QStringView>

#include <chrono>

namespace OCC
{

/**
 * @brief Decides how the client reacts when no system tray is available at startup.
 */
class TrayStartupPolicy
{
public:
    /** @brief Reaction once the initial wait for the system tray is over. */
    enum class StartupAction {
        ShowTray,
        ShowMainDialogAndRetryOnce,
        RetryInBackground,
        None,
    };

    /** @brief Reaction to one background retry. */
    enum class RetryAction {
        ShowTray,
        RetryLater,
        ShowMainDialog,
    };

    /** @brief Delay of the single tray retry after the main dialog was shown on an interactive start. */
    static constexpr std::chrono::seconds interactiveRetryDelay{10};

    /** @brief Interval between tray checks while retrying in the background. */
    static constexpr std::chrono::seconds backgroundRetryInterval{5};

    /** @brief Number of tray checks while retrying in the background before the main dialog is shown instead. */
    static constexpr int maxBackgroundRetries = 24;

    /**
     * @brief Whether a desktop session string names the given desktop.
     *
     * @param desktopSession Value of XDG_CURRENT_DESKTOP (a colon-separated list such as "ubuntu:GNOME") or DESKTOP_SESSION.
     * @param desktopName Desktop to look for; compared case-insensitively with each entry.
     */
    [[nodiscard]] static bool isDesktopSession(const QString &desktopSession, const QStringView desktopName)
    {
        const auto entries = QStringView{desktopSession}.split(u':', Qt::SkipEmptyParts);
        for (const auto &entry : entries) {
            if (entry.compare(desktopName, Qt::CaseInsensitive) == 0) {
                return true;
            }
        }
        return false;
    }

    /**
     * @brief Reaction to the system tray state once the initial wait for it is over.
     *
     * Without accounts the setup wizard is shown, so nothing else is needed. A start with --background and any
     * start on Ubuntu keep checking for the tray and show the main dialog only if it does not appear.
     */
    [[nodiscard]] static StartupAction startupAction(const bool trayAvailable, const bool backgroundMode, const bool hasAccounts, const QString &desktopSession)
    {
        if (trayAvailable) {
            return StartupAction::ShowTray;
        }
        if (!hasAccounts) {
            return StartupAction::None;
        }
        if (backgroundMode || isDesktopSession(desktopSession, u"ubuntu")) {
            return StartupAction::RetryInBackground;
        }
        return StartupAction::ShowMainDialogAndRetryOnce;
    }

    /**
     * @brief Reaction to a background tray check.
     *
     * @param trayAvailable Whether the system tray is available now.
     * @param retry Number of this check, starting at 1.
     */
    [[nodiscard]] static constexpr RetryAction backgroundRetryAction(const bool trayAvailable, const int retry)
    {
        if (trayAvailable) {
            return RetryAction::ShowTray;
        }
        if (retry >= maxBackgroundRetries) {
            return RetryAction::ShowMainDialog;
        }
        return RetryAction::RetryLater;
    }
};

}
