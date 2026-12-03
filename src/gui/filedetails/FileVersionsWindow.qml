/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Window
import QtQuick.Layouts
import QtQuick.Controls

import com.nextcloud.desktopclient
import Style
import "../tray"
import "../"

ApplicationWindow {
    id: root

    property string localPath: ""
    // Only set for files outside of sync folders, such as macOS File Provider items
    property var accountState: null
    property string fileId: ""

    readonly property color separatorColor: Qt.rgba(palette.text.r, palette.text.g, palette.text.b, Style.fileVersionSeparatorOpacity)

    width: Style.fileVersionsWindowWidth
    height: Style.fileVersionsWindowHeight
    flags: Qt.Dialog
    visible: true

    //: Window title, %1 is the name of the file, e.g. "report.odt"
    title: qsTr("Previous versions of %1").arg(versionsModel.fileName)

    // Asks before restoring the version in the given row, if it can be restored
    function requestRestore(row) {
        const version = versionsList.itemAtIndex(row);
        if (!version || !version.canBeRestored) {
            return;
        }

        restoreConfirmation.row = row;
        restoreConfirmation.versionTitle = version.label !== "" ? version.modifiedText + " · " + version.label : version.modifiedText;
        restoreConfirmation.previewSource = version.previewSource;
        restoreConfirmation.open();
    }

    Shortcut {
        sequences: [StandardKey.Close]
        onActivated: root.close()
    }

    FileVersionsModel {
        id: versionsModel
        localPath: root.localPath
        accountState: root.accountState
        fileId: root.fileId
    }

    Dialog {
        id: restoreConfirmation
        objectName: "restoreConfirmation"

        property int row: -1
        property string versionTitle: ""
        property string previewSource: ""

        // Like a sheet on macOS, at the top of the window; centred elsewhere
        x: (parent.width - width) / 2
        y: Qt.platform.os === "osx" ? Style.standardSpacing : (parent.height - height) / 2
        width: Math.min(parent.width - 2 * Style.standardSpacing, Style.fileVersionConfirmationWidth)
        padding: 2 * Style.standardSpacing
        modal: true
        focus: true
        title: qsTr("Restore this version?")
        // The title is part of the content, next to the preview
        header: null

        background: Rectangle {
            color: palette.window
            radius: Style.trayWindowRadius
            border.color: root.separatorColor
            border.width: Style.trayWindowBorderWidth
        }

        Overlay.modal: Rectangle {
            color: Qt.rgba(palette.shadow.r, palette.shadow.g, palette.shadow.b, Style.fileVersionModalDimOpacity)
        }

        contentItem: RowLayout {
            spacing: 2 * Style.standardSpacing

            // Return confirms like the default button of a native alert, wherever the focus is
            Shortcut {
                sequences: ["Return", "Enter"]
                enabled: restoreConfirmation.opened
                onActivated: restoreConfirmation.accept()
            }

            FileVersionThumbnail {
                Layout.alignment: Qt.AlignTop
                Layout.preferredWidth: Style.fileVersionConfirmationThumbnailSize
                Layout.preferredHeight: Style.fileVersionConfirmationThumbnailSize
                previewSource: restoreConfirmation.previewSource
                fileIconSource: versionsModel.fileIconSource
                borderColor: root.separatorColor
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Style.smallSpacing

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: restoreConfirmation.title
                    font.bold: true
                    Accessible.role: Accessible.Heading
                }

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: restoreConfirmation.versionTitle
                    color: palette.placeholderText
                }

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: qsTr("The file on the server is replaced by this version.")
                }
            }
        }

        footer: DialogButtonBox {
            padding: 2 * Style.standardSpacing
            topPadding: 0
            background: null

            Button {
                text: qsTr("Cancel")
                DialogButtonBox.buttonRole: DialogButtonBox.RejectRole
            }

            Button {
                objectName: "restoreConfirmationButton"
                text: qsTr("Restore")
                focus: true
                DialogButtonBox.buttonRole: DialogButtonBox.AcceptRole
            }
        }

        onAccepted: versionsModel.restoreVersion(restoreConfirmation.row)
        onClosed: versionsList.forceActiveFocus()
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: Style.standardSpacing
        spacing: Style.standardSpacing

        RowLayout {
            Layout.fillWidth: true
            spacing: Style.smallSpacing

            Image {
                Layout.preferredWidth: Style.trayListItemIconSize
                Layout.preferredHeight: Style.trayListItemIconSize
                source: versionsModel.fileIconSource
                sourceSize: Qt.size(width * Screen.devicePixelRatio, height * Screen.devicePixelRatio)
                fillMode: Image.PreserveAspectFit
            }

            EnforcedPlainTextLabel {
                Layout.fillWidth: true
                text: versionsModel.fileName
                font.bold: true
                elide: Text.ElideMiddle
                Accessible.role: Accessible.Heading
            }
        }

        ErrorBox {
            Layout.fillWidth: true
            visible: text !== ""
            text: versionsModel.errorMessage
        }

        EnforcedPlainTextLabel {
            Layout.fillWidth: true
            visible: text !== ""
            text: versionsModel.statusMessage
            wrapMode: Text.WordWrap
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.fillHeight: true

            color: palette.base
            radius: Style.halfTrayWindowRadius
            border.color: root.separatorColor
            border.width: Style.trayWindowBorderWidth

            ListView {
                id: versionsList
                objectName: "fileVersionsList"

                anchors.fill: parent
                anchors.margins: Style.trayWindowBorderWidth
                topMargin: Style.smallSpacing
                bottomMargin: Style.smallSpacing

                clip: true
                model: versionsModel
                // Nothing is selected until the user picks a version
                currentIndex: -1
                focus: true
                keyNavigationEnabled: true
                activeFocusOnTab: true
                Accessible.role: Accessible.List
                Accessible.name: qsTr("Previous versions")

                Keys.onReturnPressed: root.requestRestore(versionsList.currentIndex)
                Keys.onEnterPressed: root.requestRestore(versionsList.currentIndex)
                Keys.onMenuPressed: {
                    if (versionsList.currentItem) {
                        versionsList.currentItem.openContextMenu(versionsList.currentItem.width / 2, versionsList.currentItem.height / 2);
                    }
                }

                ScrollBar.vertical: ScrollBar {}

                delegate: FileVersionDelegate {
                    width: versionsList.width
                    fileIconSource: versionsModel.fileIconSource
                    restoreEnabled: versionsModel.canRestore && !versionsModel.busy
                    onRestoreRequested: root.requestRestore(index)
                }

                Connections {
                    target: versionsModel
                    function onModelReset() {
                        versionsList.currentIndex = -1;
                    }
                }

                NCBusyIndicator {
                    anchors.centerIn: parent
                    running: versionsModel.busy && versionsList.count === 0
                    visible: running
                }

                EnforcedPlainTextLabel {
                    anchors.centerIn: parent
                    width: parent.width - 2 * Style.standardSpacing
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.WordWrap
                    color: palette.placeholderText
                    visible: !versionsModel.busy && versionsModel.errorMessage === "" && versionsList.count === 0
                    text: qsTr("There are no previous versions of this file.")
                }
            }
        }

        RowLayout {
            Layout.fillWidth: true

            Item {
                Layout.fillWidth: true
            }

            Button {
                text: qsTr("Close")
                onClicked: root.close()
            }
        }
    }
}
