/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>

namespace OCC
{

/**
 * @brief Lets Return and Enter activate the focused Qt Quick push button.
 *
 * Qt Quick Controls buttons only react to Space, while Windows and Linux users expect Enter
 * to activate a focused push button as well (not macOS). Installed on the application, this filter
 * clicks the focused button of a Qt Quick window once per key press. Checkable controls
 * (check boxes, radio buttons, switches, tabs) and menu items keep their own handling.
 */
class EnterKeyButtonActivation : public QObject
{
    Q_OBJECT

public:
    explicit EnterKeyButtonActivation(QObject *parent = nullptr);

    bool eventFilter(QObject *watched, QEvent *event) override;
};

}
