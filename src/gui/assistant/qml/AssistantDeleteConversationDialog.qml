/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts

import com.nextcloud.desktopclient as NC
import Style
import "../../tray"
import "../../wizard/qml"

Dialog {
    id: root
    objectName: "assistantDeleteConversationDialog"

    required property NC.AssistantController assistantController
    required property double conversationId
    required property string conversationTitle

    modal: true
    focus: true
    height: parent ? Math.min(implicitHeight, parent.height - 2 * Style.wizardWindowMargin) : implicitHeight
    closePolicy: Popup.CloseOnEscape
    header: null
    footer: null
    onOpened: cancelButton.forceActiveFocus(Qt.PopupFocusReason)

    background: Rectangle {
        radius: Style.wizardDialogRadius
        color: Style.wizardWindowBackground
        border.width: Style.normalBorderWidth
        border.color: Style.wizardFieldBorder
    }

    contentItem: ColumnLayout {
        spacing: Style.wizardDialogSpacing
        Accessible.role: Accessible.Dialog
        Accessible.name: qsTr("Delete conversation?")

        EnforcedPlainTextLabel {
            text: qsTr("Delete conversation?")
            color: Style.wizardPrimaryText
            font.pixelSize: Style.wizardHeaderTitleFontPixelSize
            font.bold: true
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
        }

        ScrollView {
            id: titleScroll
            objectName: "assistantDeleteConversationTitleScroll"
            clip: true
            contentWidth: availableWidth
            contentHeight: titleLabel.implicitHeight
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: Style.wizardBodyFontPixelSize
            Layout.preferredHeight: titleLabel.implicitHeight

            EnforcedPlainTextLabel {
                id: titleLabel
                width: titleScroll.availableWidth
                text: root.conversationTitle
                color: Style.wizardPrimaryText
                font.pixelSize: Style.wizardBodyFontPixelSize
                wrapMode: Text.Wrap
            }
        }

        EnforcedPlainTextLabel {
            text: qsTr("This permanently deletes the conversation and its messages from the server, including in the web interface.")
            color: Style.wizardSecondaryText
            font.pixelSize: Style.wizardBodyFontPixelSize
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        RowLayout {
            spacing: Style.wizardFooterSpacing
            Layout.fillWidth: true

            Item {
                Layout.fillWidth: true
            }

            WizardButton {
                id: cancelButton
                objectName: "assistantDeleteConversationCancelButton"
                text: qsTr("Cancel")
                onClicked: root.reject()
            }

            WizardButton {
                objectName: "assistantDeleteConversationConfirmButton"
                text: qsTr("Delete")
                palette.buttonText: Style.wizardErrorText
                enabled: root.conversationId > 0
                    && root.assistantController.assistantEnabled
                    && root.assistantController.accountConnected
                    && !root.assistantController.requestInProgress
                onClicked: {
                    root.assistantController.deleteChatConversation(root.conversationId)
                    root.close()
                }
            }
        }
    }
}
