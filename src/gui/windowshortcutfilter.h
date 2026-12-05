/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>

namespace OCC
{

/**
 * @brief Application-wide window shortcuts that are not tied to a menu bar.
 * @ingroup gui
 *
 * Install it on the application object. It handles key presses that no shortcut has claimed:
 * - `QKeySequence::Close` (⌘W on macOS) closes the active Qt Widgets window like its title-bar
 *   close button does, so a dialog is rejected. Qt Quick windows declare their own close shortcut.
 * - `QKeySequence::Preferences` (⌘, on macOS) in any client window emits settingsRequested().
 */
class WindowShortcutFilter : public QObject
{
    Q_OBJECT

public:
    using QObject::QObject;

    bool eventFilter(QObject *watched, QEvent *event) override;

Q_SIGNALS:
    void settingsRequested();
};

} // namespace OCC
