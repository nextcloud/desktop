/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import Style

Item {
    id: root

    required property ItemDelegate delegate
    required property int row
    readonly property ListView view: delegate.ListView.view
    readonly property bool touchesHighlight: view && view.activeFocus && (row === view.currentIndex || row === view.currentIndex - 1)

    visible: view && row < view.count - 1 && !touchesHighlight

    Rectangle {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.leftMargin: root.delegate.leftPadding
        anchors.rightMargin: root.delegate.rightPadding
        height: Style.normalBorderWidth
        color: Style.separatorColor(palette.windowText)
    }
}
