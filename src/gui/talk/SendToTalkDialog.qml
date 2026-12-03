/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import com.nextcloud.desktopclient
import Style
import "qrc:/qml/src/gui"
import "qrc:/qml/src/gui/tray"
import "qrc:/qml/src/gui/wizard/qml"

WizardStyledWindow {
    id: root

    required property var account
    required property string localPath
    required property string serverPath

    readonly property string fileName: root.localPath.split("/").pop()
    property string selectedToken: ""
    property string sharedConversationName: ""
    property url sharedConversationUrl
    readonly property bool shared: root.sharedConversationName !== ""

    //: Title of the dialog that shares a file into a Talk conversation. %1 is the file or folder name.
    title: qsTr("Send \"%1\" to Talk").arg(root.fileName)
    width: Style.sendToTalkDialogWidth
    height: Style.sendToTalkDialogHeight
    minimumWidth: Style.sendToTalkDialogWidth
    minimumHeight: Style.compactDialogHeight

    function shareToSelectedConversation() {
        if (root.selectedToken !== "" && !conversationsModel.busy) {
            conversationsModel.shareFile(root.selectedToken, messageField.text)
        }
    }

    onClosing: Systray.destroyDialog(root)

    Shortcut {
        sequences: [StandardKey.Cancel]
        onActivated: root.close()
    }

    SendToTalkModel {
        id: conversationsModel

        account: root.account
        serverPath: root.serverPath
        filterText: searchField.text

        onFileShared: function(conversationName, conversationUrl) {
            root.sharedConversationUrl = conversationUrl
            root.sharedConversationName = conversationName
        }
    }

    WizardDialogFrame {
        id: frame

        anchors.fill: parent

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: frame.windowMargin
            spacing: Style.wizardSectionSpacing
            visible: !root.shared

            WizardTextField {
                id: searchField

                Layout.fillWidth: true
                focus: true
                placeholderText: qsTr("Search conversations")
                onTextChanged: root.selectedToken = ""
                Keys.onDownPressed: conversationList.itemAtIndex(0)?.forceActiveFocus()
            }

            ListView {
                id: conversationList
                objectName: "conversationList"

                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                spacing: Style.smallSpacing
                model: conversationsModel
                Accessible.role: Accessible.List
                Accessible.name: qsTr("Talk conversations")

                ScrollBar.vertical: ScrollBar {}

                delegate: WizardItemDelegate {
                    id: conversationDelegate

                    required property string token
                    required property string displayName
                    required property string avatarUrl

                    width: ListView.view.width
                    highlighted: conversationDelegate.token === root.selectedToken
                    text: conversationDelegate.displayName
                    Accessible.name: conversationDelegate.displayName
                    Accessible.selectable: true
                    Accessible.selected: conversationDelegate.highlighted

                    // The shared wizard row style only tints a selected row slightly; the accent border makes it stand out.
                    Binding {
                        target: conversationDelegate.background
                        property: "border.color"
                        value: Style.wizardRadioAccent
                        when: conversationDelegate.highlighted
                    }

                    contentItem: RowLayout {
                        spacing: Style.standardSpacing

                        Rectangle {
                            objectName: "selectionIndicator"
                            Layout.preferredWidth: Style.radioButtonIndicatorSize
                            Layout.preferredHeight: Style.radioButtonIndicatorSize
                            radius: width / 2
                            border.width: Style.thickBorderWidth
                            border.color: Style.wizardRadioAccent
                            color: "transparent"
                            Accessible.ignored: true

                            Rectangle {
                                anchors.centerIn: parent
                                width: parent.width / 2
                                height: parent.height / 2
                                radius: width / 2
                                color: Style.wizardRadioAccent
                                visible: conversationDelegate.highlighted
                            }
                        }

                        Image {
                            Layout.preferredWidth: Style.accountAvatarSize
                            Layout.preferredHeight: Style.accountAvatarSize
                            sourceSize.width: Style.accountAvatarSize
                            sourceSize.height: Style.accountAvatarSize
                            visible: conversationDelegate.avatarUrl !== ""
                            asynchronous: true
                            source: conversationDelegate.avatarUrl !== "" ? "image://tray-image-provider/" + conversationDelegate.avatarUrl : ""
                            Accessible.ignored: true
                        }

                        EnforcedPlainTextLabel {
                            Layout.fillWidth: true
                            text: conversationDelegate.displayName
                            color: Style.wizardPrimaryText
                            font.pixelSize: Style.wizardBodyFontPixelSize
                            elide: Text.ElideRight
                        }
                    }

                    onClicked: root.selectedToken = conversationDelegate.token
                    onDoubleClicked: {
                        root.selectedToken = conversationDelegate.token
                        root.shareToSelectedConversation()
                    }
                }

                NCBusyIndicator {
                    anchors.centerIn: parent
                    visible: conversationsModel.busy && conversationList.count === 0
                    running: visible
                }

                EnforcedPlainTextLabel {
                    anchors.fill: parent
                    visible: !conversationsModel.busy && conversationList.count === 0 && conversationsModel.errorMessage === ""
                    text: searchField.text !== "" ? qsTr("No conversations found") : qsTr("There are no conversations you can post to")
                    color: Style.wizardSecondaryText
                    font.pixelSize: Style.wizardBodyFontPixelSize
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    wrapMode: Text.Wrap
                }
            }

            WizardTextField {
                id: messageField
                objectName: "messageField"

                Layout.fillWidth: true
                visible: conversationsModel.captionSupported
                placeholderText: qsTr("Add a message (optional)")
                onAccepted: root.shareToSelectedConversation()
            }

            ErrorBox {
                Layout.fillWidth: true
                Layout.preferredHeight: visible ? implicitHeight : 0
                visible: conversationsModel.errorMessage !== ""
                text: conversationsModel.errorMessage
            }
        }

        EnforcedPlainTextLabel {
            anchors.fill: parent
            anchors.margins: frame.windowMargin
            visible: root.shared
            //: Confirmation after sharing a file into a Talk conversation. %1 is the file or folder name, %2 the conversation name.
            text: qsTr("\"%1\" was shared to %2.").arg(root.fileName).arg(root.sharedConversationName)
            color: Style.wizardPrimaryText
            font.pixelSize: Style.wizardHeaderTitleFontPixelSize
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            wrapMode: Text.Wrap
        }

        footer: [
            Item {
                Layout.fillWidth: true
            },

            WizardButton {
                text: root.shared ? qsTr("Close") : qsTr("Cancel")
                onClicked: root.close()
            },

            WizardButton {
                primary: true
                visible: !root.shared
                text: qsTr("Send")
                enabled: root.selectedToken !== "" && !conversationsModel.busy
                onClicked: root.shareToSelectedConversation()
            },

            WizardButton {
                primary: true
                visible: root.shared
                text: qsTr("Open conversation")
                onClicked: {
                    Qt.openUrlExternally(root.sharedConversationUrl)
                    root.close()
                }
            }
        ]
    }
}
