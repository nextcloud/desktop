/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>

namespace OCC::Mac::SyncStatusWidgetCenter
{

/**
 * @brief Path of the sync status snapshot in the app group container shared with the widget
 * extension, or an empty string if the container is not available.
 *
 * Must stay in sync with SyncStatusSnapshotStore.fileName in SyncStatusWidgetKit.
 */
[[nodiscard]] QString snapshotPath();

/// Asks WidgetKit to reload the sync status widget and control. Does nothing in builds without
/// BUILD_MACOS_WIDGETS.
void reloadWidgets();

} // namespace OCC::Mac::SyncStatusWidgetCenter
