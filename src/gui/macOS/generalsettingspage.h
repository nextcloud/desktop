/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

class QWidget;

namespace OCC::Mac
{

class SwiftUISettingsPage;

/**
 * @brief Creates the General settings page as a native SwiftUI view.
 *
 * It shows a GeneralSettingsModel, like the Qt Widgets page GeneralSettings, and asks the
 * same questions before changes that need the user's confirmation.
 */
[[nodiscard]] SwiftUISettingsPage *createGeneralSettingsPage(QWidget *parent);

}
