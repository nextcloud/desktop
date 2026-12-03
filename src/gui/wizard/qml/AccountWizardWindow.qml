/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import com.nextcloud.desktopclient
import Style
import "../.."
import "../../tray"

WizardStyledWindow {
    id: root

    required property QtObject controller
    property bool controllerFinished: false
    readonly property int compactHeight: Style.compactDialogHeight
    readonly property int syncOptionsHeight: Style.accountWizardSyncOptionsHeight

    minimizable: true
    width: Style.accountWizardWidth
    height: compactHeight
    minimumWidth: Math.max(Style.accountWizardWidth, wizardFrame.implicitWidth)
    minimumHeight: wizardFrame.implicitHeight

    title: ""
    function defaultHeightForCurrentStep() {
        return controller && controller.currentStep === AccountWizardController.SyncOptionsStep
            ? syncOptionsHeight
            : compactHeight
    }

    Component.onCompleted: {
        root.height = root.defaultHeightForCurrentStep()
        if (root.controller && root.controller.startLoginFlowAutomatically) {
            Qt.callLater(function() {
                root.controller.submitServerUrl()
            })
        }
    }

    onClosing: function(close) {
        if (!controllerFinished && controller) {
            controller.cancel()
        }
    }

    Shortcut {
        sequences: [StandardKey.Cancel]
        onActivated: {
            if (root.controller) {
                root.controller.cancel()
            }
        }
    }

    Connections {
        target: controller

        function onFinished() {
            root.controllerFinished = true
            root.close()
        }

        function onAdvancedOptionsRequested() {
            advancedOptionsDialog.open()
        }

        function onProxySettingsRequested() {
            proxySettingsDialog.open()
        }

        function onClientCertificateDialogRequested() {
            clientCertificateDialog.open()
        }

        function onSecureConnectionFailed(host, retryHttpOnly) {
            secureConnectionFailureDialog.host = host
            secureConnectionFailureDialog.retryHttpOnly = retryHttpOnly
            secureConnectionFailureDialog.open()
        }

        function onCurrentStepChanged() {
            root.height = root.defaultHeightForCurrentStep()
        }
    }

    AdvancedOptionsDialog {
        id: advancedOptionsDialog
        x: Math.round((root.width - width) / 2)
        y: Math.round((root.height - height) / 2)
        controller: root.controller
    }

    ProxySettingsDialog {
        id: proxySettingsDialog
        x: Math.round((root.width - width) / 2)
        y: Math.round((root.height - height) / 2)
        controller: root.controller
    }

    ClientCertificateDialog {
        id: clientCertificateDialog
        x: Math.round((root.width - width) / 2)
        y: Math.round((root.height - height) / 2)
        controller: root.controller
    }

    Dialog {
        id: secureConnectionFailureDialog

        property string host: ""
        property bool retryHttpOnly: false

        modal: true
        width: Style.wizardDialogMaximumWidth
        height: secureConnectionContent.implicitHeight + topPadding + bottomPadding
        padding: Style.wizardWindowMargin
        x: Math.round((root.width - width) / 2)
        y: Math.round((root.height - height) / 2)
        header: null
        footer: null

        background: Rectangle {
            radius: Style.wizardDialogRadius
            color: Style.wizardWindowBackground
        }

        contentItem: ColumnLayout {
            id: secureConnectionContent

            spacing: 14
            Accessible.role: Accessible.Dialog
            Accessible.name: qsTr("Secure connection failed")

            EnforcedPlainTextLabel {
                text: qsTr("Connect to %1?").arg(secureConnectionFailureDialog.host)
                color: Style.wizardPrimaryText
                font.pixelSize: Style.pixelSize + 8
                font.bold: true
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }

            EnforcedPlainTextLabel {
                text: secureConnectionFailureDialog.retryHttpOnly
                    ? qsTr("The secure connection failed. You can retry without encryption, or add a client certificate and try again.")
                    : qsTr("The secure connection failed. You can add a client certificate and try again.")
                color: Style.wizardSecondaryText
                font.pixelSize: Style.pixelSize + 2
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }

            ColumnLayout {
                id: secureConnectionButtonColumn

                readonly property int buttonWidth: Math.min(secureConnectionContent.width,
                    Math.max(cancelButton.implicitWidth, withoutTlsButton.implicitWidth, clientCertificateButton.implicitWidth))

                Layout.alignment: Qt.AlignHCenter
                Layout.topMargin: 8
                spacing: 8

                WizardButton {
                    id: cancelButton

                    primary: true
                    text: qsTr("Cancel")
                    Layout.alignment: Qt.AlignHCenter
                    Layout.preferredWidth: secureConnectionButtonColumn.buttonWidth
                    onClicked: secureConnectionFailureDialog.close()
                }

                WizardButton {
                    id: withoutTlsButton

                    visible: secureConnectionFailureDialog.retryHttpOnly
                    text: qsTr("Connect without TLS")
                    Layout.alignment: Qt.AlignHCenter
                    Layout.preferredWidth: secureConnectionButtonColumn.buttonWidth
                    onClicked: {
                        secureConnectionFailureDialog.close()
                        root.controller.retrySecureConnectionWithoutTls()
                    }
                }

                WizardButton {
                    id: clientCertificateButton

                    text: qsTr("Use client certificate")
                    Layout.alignment: Qt.AlignHCenter
                    Layout.preferredWidth: secureConnectionButtonColumn.buttonWidth
                    onClicked: {
                        secureConnectionFailureDialog.close()
                        root.controller.useClientCertificateForSecureConnection()
                    }
                }
            }
        }
    }

    ColumnLayout {
        id: wizardFrame

        property bool footerVisible: true
        property bool footerSeparatorVisible: false
        property int footerTopPadding: 0
        readonly property int windowMargin: Style.wizardWindowMargin
        readonly property int footerButtonHeight: Style.wizardFooterButtonHeight

        anchors.fill: parent

        spacing: 0

        Loader {
            id: body

            Layout.fillWidth: true
            Layout.fillHeight: true

            Layout.leftMargin: Style.wizardWindowMargin
            Layout.rightMargin: Style.wizardWindowMargin
            Layout.topMargin: Style.wizardWindowMargin
            Layout.bottomMargin: Style.wizardWindowMargin

            sourceComponent: {
                if (!root.controller) {
                    return null
                }
                switch (root.controller.currentStep) {
                case AccountWizardController.BrowserAuthStep:
                    return browserAuthPage
                case AccountWizardController.BasicAuthStep:
                    return basicAuthPage
                case AccountWizardController.SyncOptionsStep:
                    return syncOptionsPage
                default:
                    return serverPage
                }
            }
        }

        RowLayout {
            id: footerLayout

            Layout.fillWidth: true
            Layout.preferredHeight: wizardFrame.footerVisible
                ? wizardFrame.footerButtonHeight + wizardFrame.windowMargin + wizardFrame.footerTopPadding + (wizardFrame.footerSeparatorVisible ? Style.normalBorderWidth : 0)
                : 0
            Layout.leftMargin: wizardFrame.windowMargin
            Layout.rightMargin: wizardFrame.windowMargin
            Layout.topMargin: wizardFrame.footerTopPadding + (wizardFrame.footerSeparatorVisible ? Style.normalBorderWidth : 0)
            Layout.bottomMargin: wizardFrame.windowMargin

            visible: wizardFrame.footerVisible

            spacing: Style.wizardFooterSpacing

            BrowserAuthFooter {
                controller: root.controller
                visible: root.controller && root.controller.currentStep === AccountWizardController.BrowserAuthStep
                Layout.fillWidth: visible
                Layout.fillHeight: visible
            }

            WizardButton {
                visible: root.controller
                    && root.controller.currentStep !== AccountWizardController.ServerStep
                    && root.controller.currentStep !== AccountWizardController.BrowserAuthStep
                enabled: root.controller && !root.controller.busy
                Layout.fillWidth: root.controller
                    && (root.controller.currentStep === AccountWizardController.BasicAuthStep
                        || root.controller.currentStep === AccountWizardController.SyncOptionsStep)
                Layout.preferredWidth: root.controller
                    && (root.controller.currentStep === AccountWizardController.BasicAuthStep
                        || root.controller.currentStep === AccountWizardController.SyncOptionsStep)
                    ? 1
                    : implicitWidth
                text: root.controller && root.controller.currentStep === AccountWizardController.SyncOptionsStep
                        ? qsTr("Cancel")
                        : qsTr("Back")
                onClicked: {
                    if (root.controller.currentStep === AccountWizardController.SyncOptionsStep) {
                        root.controller.cancel()
                    } else {
                        root.controller.goBack()
                    }
                }
            }

            WizardButton {
                visible: root.controller && root.controller.currentStep === AccountWizardController.SyncOptionsStep
                enabled: root.controller && !root.controller.busy
                text: qsTr("Set up later")
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                onClicked: root.controller.skipFolderConfiguration()
            }

            WizardButton {
                visible: root.controller
                    && root.controller.currentStep === AccountWizardController.SyncOptionsStep
                    && root.controller.hasAdvancedOptions
                enabled: root.controller && !root.controller.busy
                //: Name of the Advanced settings feature.
                text: qsTranslate("OCC::AdvancedSettings", "Advanced")
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                onClicked: root.controller.openAdvancedOptions()
            }

            WizardButton {
                visible: root.controller
                    && root.controller.currentStep === AccountWizardController.ServerStep
                    && !Theme.wizardHideSignupButton
                enabled: root.controller && !root.controller.busy
                text: qsTr("Sign up")
                textSuffix: "\u2197"
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                onClicked: root.controller.openSignup()
            }

            WizardButton {
                visible: root.controller
                    && root.controller.currentStep === AccountWizardController.ServerStep
                    && !Theme.wizardHideSelfHostButton
                enabled: root.controller && !root.controller.busy
                text: qsTr("Self-host")
                textSuffix: "\u2197"
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                onClicked: root.controller.openSelfHostedServerGuide()
            }

            Button {
                id: proxySettingsButton

                visible: root.controller
                    && root.controller.currentStep === AccountWizardController.ServerStep
                    && root.controller.proxySettingsAvailable
                enabled: root.controller && !root.controller.busy
                flat: true
                text: qsTr("Proxy settings")
                font.pixelSize: Style.pixelSize + 3
                font.weight: Font.Medium
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                Layout.preferredHeight: Style.wizardFooterButtonHeight
                onClicked: root.controller.openProxySettings()

                MouseArea {
                    anchors.fill: parent
                    acceptedButtons: Qt.NoButton
                    enabled: proxySettingsButton.enabled
                    hoverEnabled: enabled
                    cursorShape: Qt.PointingHandCursor
                }
            }

            Item {
                visible: root.controller
                    && root.controller.currentStep !== AccountWizardController.ServerStep
                    && root.controller.currentStep !== AccountWizardController.BrowserAuthStep
                    && root.controller.currentStep !== AccountWizardController.BasicAuthStep
                    && root.controller.currentStep !== AccountWizardController.SyncOptionsStep
                Layout.fillWidth: visible
            }

            WizardButton {
                visible: root.controller
                    && root.controller.currentStep !== AccountWizardController.ServerStep
                    && root.controller.currentStep !== AccountWizardController.BrowserAuthStep
                primary: true
                enabled: root.controller
                    && !root.controller.busy
                    && (root.controller.currentStep !== AccountWizardController.SyncOptionsStep
                        || root.controller.canFinish)
                    && (root.controller.currentStep !== AccountWizardController.BasicAuthStep
                        || root.controller.basicAuthValid)
                Layout.fillWidth: root.controller
                    && (root.controller.currentStep === AccountWizardController.BasicAuthStep
                        || root.controller.currentStep === AccountWizardController.SyncOptionsStep)
                Layout.preferredWidth: root.controller
                    && (root.controller.currentStep === AccountWizardController.BasicAuthStep
                        || root.controller.currentStep === AccountWizardController.SyncOptionsStep)
                    ? 1
                    : implicitWidth
                text: {
                    if (!root.controller) {
                        return ""
                    }
                    switch (root.controller.currentStep) {
                    case AccountWizardController.BasicAuthStep:
                        return qsTr("Connect")
                    case AccountWizardController.SyncOptionsStep:
                        return qsTr("Done")
                    default:
                        return qsTr("Log in")
                    }
                }
                onClicked: {
                    switch (root.controller.currentStep) {
                    case AccountWizardController.BasicAuthStep:
                        root.controller.submitBasicAuth()
                        break
                    case AccountWizardController.SyncOptionsStep:
                        root.controller.finish()
                        break
                    default:
                        root.controller.submitServerUrl()
                    }
                }
            }
        }
    }

    Component {
        id: serverPage
        ServerPage {
            controller: root.controller
        }
    }

    Component {
        id: browserAuthPage
        BrowserAuthPage {
            anchors.fill: parent
            controller: root.controller
        }
    }

    Component {
        id: basicAuthPage
        BasicAuthPage {
            anchors.fill: parent
            controller: root.controller
        }
    }

    Component {
        id: syncOptionsPage
        SyncOptionsPage {
            anchors.fill: parent
            controller: root.controller
        }
    }
}
