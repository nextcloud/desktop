/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import QtTest

import "../../../src/gui/common"

Item {
    id: testRoot

    width: 300
    height: 300

    NCContextMenuTextField {
        id: textField

        width: 200
        text: "report.odt"
        readOnly: true
    }

    SignalSpy {
        id: menuOpenedSpy

        target: textField.ContextMenu.menu
        signalName: "opened"
    }

    TestCase {
        name: "NCContextMenuTextField"
        when: windowShown

        // Shortcut only reacts to keys in the active window; the menu opens in a window of its own.
        function init() {
            testRoot.Window.window.requestActivate()
            menuOpenedSpy.clear()
        }

        function cleanup() {
            const menu = textField.ContextMenu.menu
            menu.close()
            tryCompare(menu, "opened", false)
            textField.text = "report.odt"
        }

        // Without the shortcut, Windows takes Shift+F10 to enter the window menu mode.
        function test_shiftF10OpensMenuOnlyWhileFocused() {
            const menu = textField.ContextMenu.menu
            testRoot.forceActiveFocus()
            tryVerify(() => testRoot.activeFocus)
            keyClick(Qt.Key_F10, Qt.ShiftModifier)
            // The shortcut is handled synchronously; a popup would be visible right away.
            verify(!menu.visible)

            textField.forceActiveFocus()
            tryVerify(() => textField.activeFocus)
            keyClick(Qt.Key_F10, Qt.ShiftModifier)
            tryCompare(menu, "opened", true)
        }

        function test_menuKeyOpensMenuWhileFocused() {
            const menu = textField.ContextMenu.menu
            textField.forceActiveFocus()
            tryVerify(() => textField.activeFocus)
            keyClick(Qt.Key_Menu)
            tryCompare(menu, "opened", true)
        }

        function test_menuFocusesFirstAvailableEntry() {
            const menu = textField.ContextMenu.menu
            verify(menu)
            textField.forceActiveFocus()
            textField.selectAll()
            textField.openContextMenu()
            tryCompare(menu, "opened", true)
            // Undo, Redo and Cut are disabled in a read-only field; Copy is the first usable entry.
            compare(menu.itemAt(menu.currentIndex).text, "Copy")
        }

        // In an empty read-only field every entry is disabled, whatever the clipboard holds.
        function test_keyboardMenuWithoutUsableEntriesCloses() {
            const menu = textField.ContextMenu.menu
            failOnWarning(/TypeError|ReferenceError/)
            textField.text = ""
            textField.forceActiveFocus()
            tryVerify(() => textField.activeFocus)
            keyClick(Qt.Key_F10, Qt.ShiftModifier)
            tryCompare(menuOpenedSpy, "count", 1)
            tryCompare(menu, "visible", false)
        }

        function test_mouseMenuWithoutUsableEntriesStaysOpen() {
            const menu = textField.ContextMenu.menu
            textField.text = ""
            mouseClick(textField, textField.width / 2, textField.height / 2, Qt.RightButton)
            tryCompare(menu, "opened", true)
        }
    }
}
