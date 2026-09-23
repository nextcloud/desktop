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
            for (const child of item.children) {
                const found = findVisibleButton(child, text)
                if (found) {
                    return found
                }
            }
            return null
        }

        function test_buttonVisibility_data() {
            return [
                { tag: "default", hideSignup: false, hideSelfHost: false, step: AccountWizardController.ServerStep, signupVisible: true, selfHostVisible: true },
                { tag: "hide signup", hideSignup: true, hideSelfHost: false, step: AccountWizardController.ServerStep, signupVisible: false, selfHostVisible: true },
                { tag: "hide Self-host", hideSignup: false, hideSelfHost: true, step: AccountWizardController.ServerStep, signupVisible: true, selfHostVisible: false },
                { tag: "hide both", hideSignup: true, hideSelfHost: true, step: AccountWizardController.ServerStep, signupVisible: false, selfHostVisible: false },
                { tag: "other step default", hideSignup: false, hideSelfHost: false, step: AccountWizardController.BasicAuthStep, signupVisible: false, selfHostVisible: false },
                { tag: "other step hide signup", hideSignup: true, hideSelfHost: false, step: AccountWizardController.BasicAuthStep, signupVisible: false, selfHostVisible: false },
                { tag: "other step hide Self-host", hideSignup: false, hideSelfHost: true, step: AccountWizardController.BasicAuthStep, signupVisible: false, selfHostVisible: false },
                { tag: "other step hide both", hideSignup: true, hideSelfHost: true, step: AccountWizardController.BasicAuthStep, signupVisible: false, selfHostVisible: false }
            ]
        }

        function test_buttonVisibility(data) {
            Theme.wizardHideSignupButton = data.hideSignup
            Theme.wizardHideSelfHostButton = data.hideSelfHost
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

        function test_signupDisabledWhileBusy() {
            const wizard = createWizard(AccountWizardController.ServerStep)
            const button = findVisibleButton(wizard.contentItem, "Sign up")
            verify(button)
            wizard.controller.busy = true
            tryCompare(button, "enabled", false)
            mouseClick(button)
            compare(wizard.controller.signupRequests, 0)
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

        function test_widthIsConstantAcrossSteps() {
            const wizard = createWizard(AccountWizardController.ServerStep)
            const steps = [
                AccountWizardController.BrowserAuthStep,
                AccountWizardController.BasicAuthStep,
                AccountWizardController.SyncOptionsStep,
                AccountWizardController.ServerStep
            ]

            compare(wizard.minimumWidth, Style.accountWizardWidth)
            compare(wizard.width, Style.accountWizardWidth)
            for (const step of steps) {
                wizard.controller.currentStep = step
                compare(wizard.width, Style.accountWizardWidth, "width changed at step " + step)
                compare(wizard.minimumWidth, Style.accountWizardWidth)
            }
            compare(wizard.height, Style.compactDialogHeight)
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
    }
}
