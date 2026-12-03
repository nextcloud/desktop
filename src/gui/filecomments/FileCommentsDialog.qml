/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import QtQuick.Controls
import Style
import com.nextcloud.desktopclient
import "../tray"
import "../wizard/qml"

ApplicationWindow {
    id: root

    required property var account
    required property string fileId
    required property string fileName

    function sendComment() {
        if (sendButton.enabled) {
            commentsModel.postComment(commentField.text)
        }
    }

    flags: Qt.Window | Qt.Dialog
    visible: true

    LayoutMirroring.enabled: Application.layoutDirection === Qt.RightToLeft
    LayoutMirroring.childrenInherit: true

    width: Style.defaultWidthFileCommentsDialog
    height: Style.defaultHeightFileCommentsDialog

    //: Title of the comments window. %1 is the name of the file or folder
    title: qsTr("Comments on %1").arg(fileName)

    color: Style.wizardWindowBackground
    palette.window: Style.wizardWindowBackground
    palette.base: Style.wizardFieldBackground
    palette.button: Style.wizardFieldBackground
    palette.mid: Style.wizardDisabledText
    palette.placeholderText: Style.wizardPlaceholderText
    palette.windowText: Style.wizardPrimaryText
    palette.text: Style.wizardPrimaryText
    palette.buttonText: Style.wizardPrimaryText

    Shortcut {
        sequences: [StandardKey.Close]
        onActivated: root.close()
    }

    Shortcut {
        objectName: "sendShortcut"
        sequences: ["Ctrl+Return", "Ctrl+Enter"]
        onActivated: root.sendComment()
    }

    onClosing: function(close) {
        Systray.destroyDialog(root)
        close.accepted = true
    }

    FileCommentsModel {
        id: commentsModel

        objectName: "commentsModel"
        account: root.account
        fileId: root.fileId

        onCommentPosted: commentField.clear()
    }

    Component.onCompleted: commentsModel.refresh()

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: Style.wizardWindowMargin
        spacing: Style.wizardSectionSpacing

        EnforcedPlainTextLabel {
            objectName: "unreadSummary"
            Layout.fillWidth: true
            visible: commentsModel.unreadCount > 0
            //: %n is the number of comments the user had not read before opening this window
            text: qsTr("%n unread comment(s)", "", commentsModel.unreadCount)
            color: Style.wizardPrimaryText
            font.bold: true
        }

        WizardTextArea {
            id: commentField

            objectName: "commentField"
            Layout.fillWidth: true
            // The window font that the comment text also uses, so a reply reads like the comments it answers
            font: root.font
            placeholderText: qsTr("Write a comment …")
            focus: true
        }

        WizardButton {
            id: sendButton

            objectName: "sendButton"
            Layout.alignment: Qt.AlignRight
            primary: true
            text: qsTr("Send")
            enabled: !commentsModel.busy && commentField.text.trim() !== ""
            onClicked: root.sendComment()
        }

        EnforcedPlainTextLabel {
            objectName: "errorLabel"
            Layout.fillWidth: true
            visible: commentsModel.errorMessage !== ""
            text: commentsModel.errorMessage
            color: Style.wizardErrorText
            wrapMode: Text.Wrap
        }

        ListView {
            id: commentsList

            objectName: "commentsList"
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            spacing: Style.smallSpacing
            model: commentsModel
            boundsBehavior: Flickable.StopAtBounds
            Accessible.role: Accessible.List
            Accessible.name: qsTr("Comments")

            ScrollBar.vertical: ScrollBar {}

            delegate: FileCommentDelegate {
                width: ListView.view.width
            }

            EnforcedPlainTextLabel {
                objectName: "noCommentsLabel"
                anchors.centerIn: parent
                visible: commentsList.count === 0 && !commentsModel.busy && commentsModel.errorMessage === ""
                text: qsTr("No comments yet")
                color: Style.wizardSecondaryText
            }

            NCBusyIndicator {
                anchors.centerIn: parent
                visible: commentsList.count === 0 && commentsModel.busy
                running: visible
            }
        }

        EnforcedPlainTextLabel {
            objectName: "olderCommentsHint"
            Layout.fillWidth: true
            visible: commentsModel.hasOlderComments
            text: qsTr("Older comments are not shown here. Open the file in the browser to see them.")
            color: Style.wizardSecondaryText
            wrapMode: Text.Wrap
        }
    }
}
