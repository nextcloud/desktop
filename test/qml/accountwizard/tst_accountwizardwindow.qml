/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtTest
import com.nextcloud.desktopclient
import Style

import "../../../src/gui/wizard/qml"

Item {
    id: testRoot

    width: 200
    height: 100

    Component {
        id: controllerComponent

        AccountWizardController {}
    }

    Component {
        id: windowComponent

        AccountWizardWindow {}
    }

    Component {
        id: clientCertificateDialogComponent

        ClientCertificateDialog {}
    }

    TestCase {
        id: testCase

        property var wizard: null

        name: "AccountWizardWindow"
        when: windowShown

        function createWizard(step) {
            const controller = createTemporaryObject(controllerComponent, testRoot, { currentStep: step })
            verify(controller)
            wizard = windowComponent.createObject(testRoot, { controller: controller, visible: true })
            verify(wizard)
            return wizard
        }

        // The window must go before its temporary controller, which is destroyed right after cleanup().
        function cleanup() {
            if (wizard) {
                wizard.destroy()
                wizard = null
                wait(0)
            }
            Theme.wizardHideSelfHostButton = false
            Theme.wizardHideSignupButton = false
        }

        function findVisibleButton(item, text) {
            if (item.visible && item.text === text && item.hasOwnProperty("clicked")) {
                return item
            }
            for (let i = 0; i < item.children.length; ++i) {
                const found = findVisibleButton(item.children[i], text)
                if (found) {
                    return found
                }
            }
            return null
        }

        function buttonLabel(button) {
            for (let i = 0; i < button.contentItem.children.length; ++i) {
                const child = button.contentItem.children[i]
                if (child.objectName === "wizardButtonText") {
                    return child
                }
            }
            return null
        }

        function relabel(wizard, text, newText) {
            const button = findVisibleButton(wizard.contentItem, text)
            verify(button, "no visible button labelled " + text)
            button.text = newText
            return button
        }

        function test_selfHostVisibility_data() {
            return [
                { tag: "default", hidden: false, step: AccountWizardController.ServerStep, expected: true },
                { tag: "hidden by branding", hidden: true, step: AccountWizardController.ServerStep, expected: false },
                { tag: "other step", hidden: false, step: AccountWizardController.BasicAuthStep, expected: false },
                { tag: "hidden on other step", hidden: true, step: AccountWizardController.BasicAuthStep, expected: false }
            ]
        }

        function test_selfHostVisibility(data) {
            Theme.wizardHideSelfHostButton = data.hidden
            const wizard = createWizard(data.step)
            compare(findVisibleButton(wizard.contentItem, "Self-host") !== null, data.expected)
            if (data.step === AccountWizardController.ServerStep) {
                verify(findVisibleButton(wizard.contentItem, "Sign up"))
                verify(findVisibleButton(wizard.contentItem, "Log in"))
            }
        }

        function test_signupVisibility_data() {
            const cases = []
            for (const hideSelfHost of [false, true]) {
                for (const hideSignup of [false, true]) {
                    for (const step of [AccountWizardController.ServerStep, AccountWizardController.BasicAuthStep]) {
                        cases.push({
                            tag: "self-host hidden " + hideSelfHost + ", signup hidden " + hideSignup + ", step " + step,
                            hideSelfHost: hideSelfHost,
                            hideSignup: hideSignup,
                            step: step,
                            signupVisible: step === AccountWizardController.ServerStep && !hideSignup,
                            selfHostVisible: step === AccountWizardController.ServerStep && !hideSelfHost
                        })
                    }
                }
            }
            return cases
        }

        function test_signupVisibility(data) {
            Theme.wizardHideSelfHostButton = data.hideSelfHost
            Theme.wizardHideSignupButton = data.hideSignup
            const wizard = createWizard(data.step)
            compare(findVisibleButton(wizard.contentItem, "Sign up") !== null, data.signupVisible)
            compare(findVisibleButton(wizard.contentItem, "Self-host") !== null, data.selfHostVisible)
            if (data.step === AccountWizardController.ServerStep) {
                verify(findVisibleButton(wizard.contentItem, "Log in"))
            }
        }

        function verifyFitsInWindow(root, item) {
            if (!item.visible) {
                return
            }
            if (item !== root && item.width > 0 && item.height > 0) {
                const rect = item.mapToItem(root, 0, 0, item.width, item.height)
                verify(rect.x >= 0 && rect.y >= 0
                       && rect.x + rect.width <= root.width + 0.5
                       && rect.y + rect.height <= root.height + 0.5,
                       item + " (" + (item.text || "") + ") is outside the window: " + JSON.stringify(rect))
            }
            // Middle-elided text such as folder paths is meant to shorten.
            if (item.truncated !== undefined && item.elide !== Text.ElideMiddle) {
                verify(!item.truncated, "\"" + item.text + "\" is truncated")
            }
            for (let i = 0; i < item.children.length; ++i) {
                verifyFitsInWindow(root, item.children[i])
            }
        }

        function test_minimumSizeFitsContent_data() {
            return [
                { tag: "server", step: AccountWizardController.ServerStep },
                { tag: "browser auth", step: AccountWizardController.BrowserAuthStep },
                { tag: "basic auth", step: AccountWizardController.BasicAuthStep },
                { tag: "sync options", step: AccountWizardController.SyncOptionsStep }
            ]
        }

        function test_minimumSizeFitsContent(data) {
            const wizard = createWizard(AccountWizardController.ServerStep)
            wizard.controller.currentStep = data.step
            // Let the previous page go away and the layout settle before shrinking the window.
            wait(50)

            tryVerify(() => {
                wizard.width = wizard.minimumWidth
                wizard.height = wizard.minimumHeight
                wait(50)
                return wizard.width === wizard.minimumWidth && wizard.height === wizard.minimumHeight
            })
            verifyFitsInWindow(wizard.contentItem, wizard.contentItem)
        }

        function test_syncOptionsFooterFitsGermanLabels() {
            if (Qt.platform.os !== "osx") {
                skip("Style.accountWizardWidth was measured with the macOS system font")
            }

            const wizard = createWizard(AccountWizardController.SyncOptionsStep)
            const buttons = [
                relabel(wizard, "Cancel", "Abbrechen"),
                relabel(wizard, "Set up later", "Später einrichten"),
                relabel(wizard, "Advanced", "Fortgeschritten"),
                relabel(wizard, "Done", "Erledigt")
            ]

            for (const button of buttons) {
                const label = buttonLabel(button)
                verify(label)
                tryVerify(() => label.width > 0)
                verify(!label.truncated, button.text + " is truncated")
            }
        }

        function test_chooseButtonGrowsWithLabel() {
            const wizard = createWizard(AccountWizardController.SyncOptionsStep)
            const button = relabel(wizard, "Choose", "Auswählen")
            const label = buttonLabel(button)

            tryVerify(() => button.implicitWidth > Style.wizardInlineButtonMinimumWidth)
            tryCompare(button, "width", button.implicitWidth)
            verify(!label.truncated)
        }

        function test_chooseButtonKeepsMinimumWidthForShortLabel() {
            const wizard = createWizard(AccountWizardController.SyncOptionsStep)
            const button = relabel(wizard, "Choose", "OK")

            tryVerify(() => button.implicitWidth < Style.wizardInlineButtonMinimumWidth)
            tryCompare(button, "width", Style.wizardInlineButtonMinimumWidth)
        }

        function test_overlongFooterLabelElidesInsideWindow() {
            const wizard = createWizard(AccountWizardController.SyncOptionsStep)
            const button = relabel(wizard, "Set up later", "Später einrichten ".repeat(20))
            const label = buttonLabel(button)

            tryVerify(() => label.truncated)
            const rightEdge = button.mapToItem(wizard.contentItem, button.width, 0).x
            verify(rightEdge <= wizard.width - Style.wizardWindowMargin, "button overflows to " + rightEdge)
        }

        // Escape and outside clicks close the dialog without Cancel; the input must still be cleared.
        function test_closingClientCertificateDialogClearsInput() {
            const controller = createTemporaryObject(controllerComponent, testRoot)
            const dialog = createTemporaryObject(clientCertificateDialogComponent, testRoot, { controller: controller })
            dialog.open()
            tryVerify(() => dialog.opened)

            dialog.close()

            tryCompare(controller, "clearClientCertificateInputCount", 1)
        }
    }
}
