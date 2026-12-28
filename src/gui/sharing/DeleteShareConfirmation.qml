/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts

import Style
import "qrc:/qml/src/gui/tray"
import "qrc:/qml/src/gui/wizard/qml"

Dialog {
    id: root
    objectName: "deleteShareConfirmation"

    signal deleteRequested
    signal cancelled

    modal: true
    title: qsTr("Delete share?")
    width: Style.wizardDialogMaximumWidth
    padding: Style.wizardWindowMargin
    header: null
    footer: null

    background: Rectangle {
        radius: Style.wizardDialogRadius
        color: Style.wizardWindowBackground
        border.width: Style.normalBorderWidth
        border.color: Style.wizardFieldBorder
    }

    contentItem: ColumnLayout {
        spacing: Style.wizardDialogSpacing
        Accessible.role: Accessible.Dialog
        Accessible.name: root.title

        EnforcedPlainTextLabel {
            Layout.fillWidth: true
            text: root.title
            color: Style.wizardPrimaryText
            font.pixelSize: Style.wizardHeaderTitleFontPixelSize
            font.bold: true
            wrapMode: Text.Wrap
        }

        EnforcedPlainTextLabel {
            Layout.fillWidth: true
            text: qsTr("This removes the share and its access for all recipients.")
            color: Style.wizardSecondaryText
            font.pixelSize: Style.wizardBodyFontPixelSize
            wrapMode: Text.Wrap
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: Style.wizardFooterSpacing
            spacing: Style.wizardFooterSpacing

            Item {
                Layout.fillWidth: true
            }

            WizardButton {
                objectName: "cancelDeleteShareButton"
                text: qsTr("Cancel")
                onClicked: root.reject()
            }

            WizardButton {
                objectName: "confirmDeleteShareButton"
                primary: true
                text: qsTr("Delete")
                onClicked: root.accept()
            }
        }
    }

    onAccepted: deleteRequested()
    onRejected: cancelled()
}
