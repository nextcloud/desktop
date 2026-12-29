/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts

import com.nextcloud.desktopclient as NC
import Style
import "../../tray"

FocusScope {
    id: root
    objectName: "assistantMessageDelegate"

    required property NC.AssistantController assistantController
    required property string messageRole
    required property string messageText
    required property string dateText
    required property var attachments

    readonly property var displayedAttachments: root.assistantController.chatAttachments(root.messageText, root.attachments)
    readonly property bool isAssistantMessage: root.messageRole !== "user"
    property bool showTimeForFocus: false

    implicitHeight: messageBubble.implicitHeight
    onActiveFocusChanged: showTimeForFocus = activeFocus && !bubbleHover.hovered && !touch.pressed

    Rectangle {
        id: messageBubble

        anchors {
            left: root.isAssistantMessage ? parent.left : undefined
            right: root.isAssistantMessage ? undefined : parent.right
            leftMargin: Style.extraSmallSpacing
            rightMargin: Style.extraSmallSpacing
        }
        width: Math.min(root.width * Style.assistantMessageMaximumWidthRatio,
            Math.max(root.displayedAttachments.length > 0 ? Style.assistantAttachmentPreviewSize : Style.assistantMessageMinimumWidth,
                messageTextItem.textItem.implicitWidth + Style.assistantMessageTextWidthPadding))
        implicitHeight: messageColumn.implicitHeight + Style.standardSpacing * 2
        radius: Style.mediumRoundedButtonRadius
        color: root.isAssistantMessage
            ? Style.wizardRowBackground
            : Style.wizardPrimaryButtonBackground

        HoverHandler {
            id: bubbleHover
            blocking: false
            onHoveredChanged: {
                if (hovered) {
                    root.showTimeForFocus = false
                }
            }
        }

        TapHandler {
            id: touch
            acceptedDevices: PointerDevice.TouchScreen
        }

        ColumnLayout {
            id: messageColumn
            anchors {
                left: parent.left
                right: parent.right
                top: parent.top
                margins: Style.standardSpacing
            }
            spacing: Style.wizardFooterSpacing

            AssistantMessageText {
                id: messageTextItem
                assistantController: root.assistantController
                text: root.messageText
                visible: root.messageText.length > 0
                textColor: root.isAssistantMessage
                    ? Style.wizardPrimaryText
                    : Style.wizardSelectedText
                linkColor: root.isAssistantMessage
                    ? Style.wizardRadioAccent
                    : Style.wizardSelectedText
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                onLinkActivated: link => {
                    const url = root.assistantController.chatLinkUrl(link)
                    if (url.toString().length > 0) {
                        Qt.openUrlExternally(url)
                    }
                }
            }

            Repeater {
                model: root.displayedAttachments
                delegate: AssistantAttachmentDelegate {
                    required property var modelData
                    assistantController: root.assistantController
                    attachmentData: modelData
                    primaryTextColor: root.isAssistantMessage ? Style.wizardPrimaryText : Style.wizardSelectedText
                    secondaryTextColor: root.isAssistantMessage ? Style.wizardSecondaryText : Style.wizardSelectedText
                    Layout.fillWidth: true
                }
            }
        }
    }

    EnforcedPlainTextLabel {
        objectName: "assistantMessageTimestamp"
        anchors {
            left: root.isAssistantMessage ? messageBubble.right : root.left
            right: root.isAssistantMessage ? root.right : messageBubble.left
            leftMargin: Style.standardSpacing
            rightMargin: Style.standardSpacing
            bottom: messageBubble.bottom
        }
        height: Math.min(messageBubble.height, implicitHeight + 2 * Style.standardSpacing)
        text: root.dateText
        color: Style.wizardSecondaryText
        font.pixelSize: Style.subLinePixelSize
        horizontalAlignment: root.isAssistantMessage ? Text.AlignLeft : Text.AlignRight
        verticalAlignment: Text.AlignVCenter
        wrapMode: Text.Wrap
        elide: Text.ElideRight
        opacity: text.length > 0 && (bubbleHover.hovered || touch.pressed || root.showTimeForFocus) ? 1 : 0

        Behavior on opacity {
            OpacityAnimator {
                duration: Style.shortAnimationDuration
                easing.type: Easing.OutQuad
            }
        }
    }
}
