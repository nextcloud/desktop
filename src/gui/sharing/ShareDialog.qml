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
import "qrc:/qml/src/gui"
import "qrc:/qml/src/gui/filedetails" as FileDetailsUi
import "qrc:/qml/src/gui/tray"
import "qrc:/qml/src/gui/wizard/qml"

WizardStyledWindow {
    id: dialog
    visible: true

    required property var account
    property var accountState: null
    property var providerItem: null
    property string localPath: ""
    property string shortLocalPath: dialog.localPath.split("/").reverse()[0]
    property string fileId: ""
    property string remotePath: ""
    property Share selectedShare
    property bool hasSelectedShare: false
    property bool advancedSettingsVisible: false
    property var sharePendingDeletion: null
    property bool activatingShare: false
    property string shareActivationError: ""
    property alias controller: controllerObject
    //: Generic fallback name for a shared item when its name is unavailable.
    readonly property string fallbackItemName: qsTr("File")

    property FileDetails fileDetails: FileDetails {
        localPath: dialog.providerItem ? "" : dialog.localPath
        Component.onCompleted: {
            if (dialog.providerItem) {
                setProviderItem(dialog.accountState, dialog.providerItem)
            }
        }
    }

    //: %1 is the name of the item. "Share" is a verb.
    title: qsTr("Share \"%1\"").arg(dialog.fileDetails.name || dialog.shortLocalPath || dialog.fallbackItemName)
    width: Style.sharingDialogWidth
    height: Style.sharingDialogHeight
    minimumWidth: Style.dialogWidth
    minimumHeight: Style.compactDialogHeight

    function currentShares() {
        return controllerObject ? Array.from(controllerObject.shares || []) : []
    }

    function reconcileSelectedShare() {
        const shares = dialog.currentShares()
        if (dialog.hasSelectedShare && dialog.selectedShare && shares.indexOf(dialog.selectedShare) !== -1) {
            return
        }

        dialog.hasSelectedShare = false
    }

    function shareTitle(share): string {
        if (!share || !share.recipients) {
            //: "Share" is a noun referring to the share whose settings are shown.
            return qsTr("Share settings")
        }

        const names = []
        for (const recipient of Array.from(share.recipients)) {
            if (recipient) {
                const name = recipient.displayName || recipient.value
                if (name) {
                    names.push(name)
                }
            }
        }
        if (names.length > 0) {
            //: %1 is a list of recipient names. "Share" is a verb.
            return qsTr("Share with %1").arg(names.join(", "))
        }
        //: "Share" is a noun referring to a newly created share.
        return qsTr("New share")
    }

    function fileMetadataText(): string {
        const details = []
        if (dialog.fileDetails.sizeString) {
            details.push(dialog.fileDetails.sizeString)
        }
        if (dialog.fileDetails.lastChangedString) {
            details.push(dialog.fileDetails.lastChangedString)
        }
        const owner = dialog.account ? (dialog.account.davDisplayName || dialog.account.davUser) : ""
        if (owner) {
            details.push(owner)
        }
        return details.join(" · ")
    }

    function copyToClipboard(value: string): void {
        if (value.length === 0) {
            return
        }

        clipboardHelper.text = value
        clipboardHelper.selectAll()
        clipboardHelper.copy()
        clipboardHelper.clear()

        linkCopiedToolTip.open()
        linkCopiedToolTip.contentItem.Accessible.announce(linkCopiedToolTip.text, Accessible.Polite)
    }

    onSelectedShareChanged: {
        dialog.activatingShare = false
        dialog.shareActivationError = ""
        dialog.advancedSettingsVisible = false
    }

    onHasSelectedShareChanged: {
        if (!dialog.hasSelectedShare) {
            dialog.advancedSettingsVisible = false
        }
    }

    SharingController {
        id: controllerObject
        objectName: "sharingController"
    }

    TextEdit {
        id: clipboardHelper
        visible: false
    }

    ToolTip {
        id: linkCopiedToolTip
        objectName: "linkCopiedToolTip"

        parent: dialog.contentItem
        x: (parent.width - width) / 2
        y: parent.height - height - Style.sharingDialogWindowMargin
        timeout: Style.veryLongAnimationDuration
        //: Short confirmation shown at the bottom of the share dialog after a link was copied.
        text: qsTr("Link copied to clipboard")
    }

    Shortcut {
        sequences: [StandardKey.Cancel]
        onActivated: dialog.close()
    }

    Component.onCompleted: {
        controllerObject.account = dialog.account
        controllerObject.initialize(dialog.fileId)
    }

    Connections {
        target: controllerObject

        function onSharesChanged() {
            dialog.reconcileSelectedShare()
        }

        function onShareActivated(share) {
            if (share === dialog.selectedShare) {
                dialog.activatingShare = false
                dialog.hasSelectedShare = false
            }
        }

        function onShareActivationFailed(share, error) {
            if (share === dialog.selectedShare) {
                dialog.activatingShare = false
                dialog.shareActivationError = error
            } else if (share && share.publicLink) {
                dialog.shareActivationError = error
            }
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.topMargin: Style.sharingDialogWindowMargin
        spacing: 0

        RowLayout {
            Layout.leftMargin: Style.sharingDialogWindowMargin
            Layout.rightMargin: Style.sharingDialogWindowMargin
            Layout.bottomMargin: Style.sharingDialogWindowMargin
            spacing: Style.sharingDialogWindowMargin

            Layout.fillWidth: true

            WizardButton {
                objectName: "backToShareListButton"
                Layout.preferredWidth: visible ? implicitHeight : 0
                Layout.preferredHeight: implicitHeight
                visible: dialog.hasSelectedShare
                text: ""
                leftPadding: 0
                rightPadding: 0
                iconSource: "image://svgimage-custom-color/back.svg/" + palette.buttonText
                Accessible.name: dialog.advancedSettingsVisible ? qsTr("Back to share details") : qsTr("Back to shares")
                ToolTip.visible: hovered
                ToolTip.text: Accessible.name
                onClicked: {
                    if (dialog.advancedSettingsVisible) {
                        dialog.advancedSettingsVisible = false
                    } else {
                        dialog.hasSelectedShare = false
                    }
                }
            }

            FileDetailsUi.FileDetailsThumbnail {
                Layout.alignment: Qt.AlignVCenter
                visible: dialog.localPath.length > 0
                iconSource: visible ? dialog.fileDetails.iconUrl : ""
                thumbnailSource: dialog.fileDetails.thumbnailUrl
            }

            ColumnLayout {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                spacing: Style.extraSmallSpacing

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true

                    objectName: "shareDialogTitle"
                    text: dialog.advancedSettingsVisible
                        ? qsTr("Sharing settings")
                        : (dialog.fileDetails.name || dialog.shortLocalPath || dialog.fallbackItemName)
                    elide: Text.ElideRight
                    font.pointSize: Style.subheaderFontPtSize
                    font.bold: true
                }

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true

                    objectName: "shareDialogSubtitle"
                    text: dialog.advancedSettingsVisible
                        ? (dialog.fileDetails.name || dialog.shortLocalPath || dialog.fallbackItemName)
                        : dialog.fileMetadataText()
                    color: Qt.alpha(Qt.platform.os === "osx" ? dialog.palette.windowText : dialog.palette.text, Style.fileDetailsSecondaryTextOpacity)
                    elide: Text.ElideRight
                    font.pointSize: Style.defaultFontPtSize
                    visible: text.length > 0
                }
            }

            WizardButton {
                objectName: "advancedSettingsButton"
                Layout.preferredWidth: visible ? implicitHeight : 0
                Layout.preferredHeight: implicitHeight
                visible: dialog.hasSelectedShare
                    && !dialog.advancedSettingsVisible
                text: ""
                leftPadding: 0
                rightPadding: 0
                iconSource: "image://svgimage-custom-color/settings.svg/" + palette.buttonText
                Accessible.name: qsTr("Advanced sharing settings")
                ToolTip.visible: hovered
                ToolTip.text: Accessible.name
                onClicked: dialog.advancedSettingsVisible = true
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: Style.normalBorderWidth
            color: Style.wizardRowBorder
        }

        StackLayout {
            objectName: "shareStackLayout"
            Layout.fillWidth: true
            Layout.fillHeight: true
            currentIndex: dialog.hasSelectedShare ? 1 : 0

            ShareListPage {
                objectName: "shareListPage"
                Layout.fillWidth: true
                Layout.fillHeight: true
                account: dialog.account
                sharingController: controllerObject
                fileId: dialog.fileId
                remotePath: dialog.remotePath
                activationError: dialog.shareActivationError

                onShareSelected: share => {
                    dialog.selectedShare = share
                    dialog.hasSelectedShare = true
                }
                onCopyRequested: value => dialog.copyToClipboard(value)
                onDeleteRequested: share => {
                    dialog.sharePendingDeletion = share
                    deleteShareConfirmation.open()
                }
                onClearActivationError: dialog.shareActivationError = ""
            }

            ShareDetailsFrame {
                id: shareDetailsFrame
                objectName: "shareDetailsFrame"

                onCopyRequested: value => dialog.copyToClipboard(value)

                account: dialog.account
                sharingController: controllerObject
                share: dialog.selectedShare
                advancedSettingsVisible: dialog.advancedSettingsVisible
                activatingShare: dialog.activatingShare
                activationError: dialog.shareActivationError

                onDeleteRequested: share => {
                    dialog.sharePendingDeletion = share
                    deleteShareConfirmation.open()
                }
                onCloseRequested: dialog.hasSelectedShare = false
                onCancelRequested: controllerObject.destroyShare(dialog.selectedShare)
                onSaveRequested: {
                    dialog.shareActivationError = ""
                    dialog.activatingShare = true
                    controllerObject.activateShare(dialog.selectedShare)
                }
            }
        }
    }

    DeleteShareConfirmation {
        id: deleteShareConfirmation

        anchors.centerIn: parent
        onDeleteRequested: {
            if (dialog.sharePendingDeletion) {
                if (dialog.selectedShare === dialog.sharePendingDeletion) {
                    dialog.hasSelectedShare = false
                }
                controllerObject.destroyShare(dialog.sharePendingDeletion)
            }
            dialog.sharePendingDeletion = null
        }

        onCancelled: dialog.sharePendingDeletion = null
    }
}
