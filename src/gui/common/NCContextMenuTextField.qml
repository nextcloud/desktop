/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

TextField {
    id: root

    selectByMouse: true

    property bool contextMenuOpenedByKeyboard: false

    function openContextMenu() {
        contextMenuOpenedByKeyboard = true
        contextMenu.popup(root, root.cursorRectangle.x, root.cursorRectangle.y + root.cursorRectangle.height)
    }

    // Without a registered shortcut, Qt passes Shift+F10 on to Windows, which then enters the
    // window menu mode instead of opening this menu. Right clicks open it through ContextMenu.
    Shortcut {
        sequences: ["Shift+F10", "Menu"]
        enabled: root.activeFocus
        onActivated: root.openContextMenu()
    }

    ContextMenu.menu: Menu {
        id: contextMenu

        objectName: "textFieldContextMenu"

        // Keyboard users land on the first available entry instead of the unnamed menu.
        onOpened: {
            for (let index = 0; index < count; ++index) {
                const item = itemAt(index)
                if (item instanceof MenuItem && item.enabled) {
                    currentIndex = index
                    return
                }
            }
            // Keyboard navigation skips disabled entries, so a menu without usable entries
            // sounds empty to screen reader users. Mouse users still see the disabled entries.
            if (root.contextMenuOpenedByKeyboard) {
                close()
                root.Accessible.announce(qsTr("No actions available"))
            }
        }
        onClosed: root.contextMenuOpenedByKeyboard = false

        // Match AutoSizingMenu: render the menu in its own window so that its
        // items receive mouse events correctly inside frameless windows.
        popupType: Popup.Window

        MenuItem {
            text: qsTr("Undo")
            enabled: root.canUndo && !root.readOnly
            onTriggered: root.undo()
        }

        MenuItem {
            text: qsTr("Redo")
            enabled: root.canRedo && !root.readOnly
            onTriggered: root.redo()
        }

        MenuSeparator {}

        MenuItem {
            text: qsTr("Cut")
            enabled: root.selectedText.length > 0 && root.echoMode === TextInput.Normal && !root.readOnly
            onTriggered: root.cut()
        }

        MenuItem {
            text: qsTr("Copy")
            enabled: root.selectedText.length > 0 && root.echoMode === TextInput.Normal
            onTriggered: root.copy()
        }

        MenuItem {
            text: qsTr("Paste")
            enabled: root.canPaste && !root.readOnly
            onTriggered: root.paste()
        }

        MenuItem {
            text: qsTr("Delete")
            enabled: root.selectedText.length > 0 && !root.readOnly
            onTriggered: root.remove(root.selectionStart, root.selectionEnd)
        }

        MenuSeparator {}

        MenuItem {
            text: qsTr("Select All")
            enabled: root.length > 0
            onTriggered: root.selectAll()
        }
    }
}
