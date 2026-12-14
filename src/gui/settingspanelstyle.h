/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef SETTINGSPANELSTYLE_H
#define SETTINGSPANELSTYLE_H

#include <QString>

class QWidget;
class QLabel;
class QLayout;

namespace OCC::SettingsPanelStyle {

[[nodiscard]] QString panelColorCss();
void applyDialogLayout(QLayout *layout);
void applyRowLayout(QLayout *layout);
void apply(QWidget *root);
void applyManagedLabelStyle(QLabel *label);

} // namespace OCC::SettingsPanelStyle

#endif // SETTINGSPANELSTYLE_H
