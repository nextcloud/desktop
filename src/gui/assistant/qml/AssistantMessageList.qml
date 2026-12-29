/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls.Basic

import com.nextcloud.desktopclient as NC
import Style
import "../../tray"

ScrollView {
    id: root
    objectName: "assistantMessageList"

    required property NC.AssistantController assistantController

    readonly property alias count: messages.count

    function itemAtIndex(index) {
        return messages.itemAt(index)
    }

    function forceLayout() {
        rows.forceLayout()
    }

    implicitWidth: 0
    implicitHeight: 0
    contentWidth: availableWidth
    clip: true
    ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
    ScrollBar.vertical.objectName: "assistantConversationScrollBar"
    ScrollBar.vertical.policy: ScrollBar.AsNeeded
    ScrollBar.vertical.active: ScrollBar.vertical.size < 1

    Flickable {
        id: viewport
        objectName: "assistantMessageViewport"
        clip: true
        flickableDirection: Flickable.VerticalFlick
        boundsBehavior: Flickable.StopAtBounds
        contentHeight: Math.max(height, rows.implicitHeight)

        readonly property real endY: Math.max(0, contentHeight - height)
        property bool followLatest: true

        // A preview can change the row height after insertion. Only follow it from the end.
        onContentYChanged: followLatest = Math.ceil(contentY) >= endY
        onEndYChanged: {
            if (followLatest || contentY >= endY) {
                scrollToLatest()
            }
        }

        function scrollToLatest() {
            followLatest = true
            contentY = endY
        }

        // Measure every loaded row so scrolling cannot change the estimated history length.
        Column {
            id: rows
            width: viewport.width
            spacing: Style.wizardSectionSpacing

            Repeater {
                id: messages
                model: root.assistantController.messages
                onItemAdded: viewport.scrollToLatest()

                delegate: AssistantMessageDelegate {
                    width: rows.width
                    assistantController: root.assistantController
                }
            }
        }

        EnforcedPlainTextLabel {
            anchors.centerIn: viewport.contentItem
            width: Math.min(parent.width, Style.assistantEmptyStateMaximumWidth)
            visible: messages.count === 0 && !root.assistantController.thinking
            text: qsTr("Start a conversation with Nextcloud Assistant.")
            color: Style.wizardSecondaryText
            font.pixelSize: Style.wizardBodyFontPixelSize
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
        }
    }
}
