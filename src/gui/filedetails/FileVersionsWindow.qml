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

    width: Style.fileVersionsWindowWidth
    height: Style.fileVersionsWindowHeight
    flags: Qt.Dialog
    visible: true

    //: Window title, %1 is the name of the file, e.g. "report.odt"
    title: qsTr("Previous versions of %1").arg(versionsModel.fileName)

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
        property string versionDate: ""

        anchors.centerIn: parent
        width: parent.width - 2 * Style.standardSpacing
        modal: true
        title: qsTr("Restore this version?")

        EnforcedPlainTextLabel {
            width: parent.width
            wrapMode: Text.Wrap
            //: %1 is the date and time of the version that will be restored
            text: qsTr("The file on the server is replaced by the version from %1.").arg(restoreConfirmation.versionDate)
        }

        footer: DialogButtonBox {
            Button {
                text: qsTr("Restore")
                DialogButtonBox.buttonRole: DialogButtonBox.AcceptRole
            }

            Button {
                text: qsTr("Cancel")
                DialogButtonBox.buttonRole: DialogButtonBox.RejectRole
            }
        }

        onAccepted: versionsModel.restoreVersion(restoreConfirmation.row)
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: Style.standardSpacing
        spacing: Style.standardSpacing

        EnforcedPlainTextLabel {
            Layout.fillWidth: true
            text: versionsModel.fileName
            font.bold: true
            elide: Text.ElideMiddle
            Accessible.role: Accessible.Heading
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

        ListView {
            id: versionsList
            objectName: "fileVersionsList"

            Layout.fillWidth: true
            Layout.fillHeight: true

            clip: true
            model: versionsModel
            keyNavigationEnabled: true
            activeFocusOnTab: true
            Accessible.role: Accessible.List
            Accessible.name: qsTr("Previous versions")

            ScrollBar.vertical: ScrollBar {}

            delegate: FileVersionDelegate {
                width: versionsList.width
                restoreEnabled: versionsModel.canRestore && !versionsModel.busy
                onRestoreRequested: (row, versionDate) => {
                    restoreConfirmation.row = row;
                    restoreConfirmation.versionDate = versionDate;
                    restoreConfirmation.open();
                }
            }

            NCBusyIndicator {
                anchors.centerIn: parent
                running: versionsModel.busy && versionsList.count === 0
                visible: running
            }

            EnforcedPlainTextLabel {
                anchors.centerIn: parent
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.WordWrap
                visible: !versionsModel.busy && versionsModel.errorMessage === "" && versionsList.count === 0
                text: qsTr("There are no previous versions of this file.")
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
