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

Pane {
    id: root
    objectName: "assistantActionConfirmation"

    required property NC.AssistantController assistantController
    readonly property var actions: assistantController.pendingActions
    readonly property bool canAnswer: !assistantController.requestInProgress
        && assistantController.accountConnected && assistantController.assistantEnabled

    readonly property real minimumPanelHeight: topPadding + bottomPadding + buttons.implicitHeight
        + contentItem.spacing + Style.wizardBodyFontPixelSize

    padding: Style.standardSpacing

    background: Rectangle {
        color: Style.assistantConfirmationBackground
        radius: Style.mediumRoundedButtonRadius

        Rectangle {
            width: Style.assistantConfirmationAccentWidth
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            color: Style.wizardRadioAccent
            radius: Style.assistantConfirmationAccentWidth / 2
        }
    }

    contentItem: ColumnLayout {
        spacing: Style.smallSpacing

        ScrollView {
            id: detailsScroll
            objectName: "assistantActionDetailsScroll"
            clip: true
            contentWidth: availableWidth
            contentHeight: details.implicitHeight
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: Style.wizardBodyFontPixelSize
            Layout.preferredHeight: Math.min(details.implicitHeight, Style.assistantActionDetailsMaximumHeight)

            ColumnLayout {
                id: details
                width: detailsScroll.availableWidth
                spacing: Style.standardSpacing

                EnforcedPlainTextLabel {
                    text: qsTr("The Assistant wants to perform sensitive actions on your behalf.")
                    wrapMode: Text.WordWrap
                    Layout.fillWidth: true
                }

                Repeater {
                    model: root.actions
                    delegate: AssistantActionDetails {
                        required property var modelData
                        action: modelData
                        validAction: root.assistantController.hasActionDetails(modelData)
                        Layout.fillWidth: true
                    }
                }
            }
        }

        RowLayout {
            id: buttons
            Layout.alignment: Qt.AlignRight
            spacing: Style.wizardFooterSpacing

            WizardButton {
                objectName: "assistantCancelActionsButton"
                text: qsTr("Cancel")
                enabled: root.canAnswer
                onClicked: root.assistantController.answerPendingActions(false)
            }
            WizardButton {
                objectName: "assistantConfirmActionsButton"
                text: qsTr("Confirm actions")
                primary: true
                enabled: root.canAnswer && root.assistantController.canConfirmPendingActions
                onClicked: root.assistantController.answerPendingActions(true)
            }
        }
    }
}
