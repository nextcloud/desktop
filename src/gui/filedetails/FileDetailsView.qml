/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

import com.nextcloud.desktopclient
import Style

StackView {
    id: root

    signal closeButtonClicked

    property alias providerItem: fileDetailsPage.providerItem
    property alias accountState: fileDetailsPage.accountState
    property alias localPath: fileDetailsPage.localPath
    property alias showCloseButton: fileDetailsPage.showCloseButton
    property alias accentColor: fileDetailsPage.accentColor
    readonly property alias fileDetails: fileDetailsPage.fileDetails
    property bool backgroundsVisible: true

    background: Rectangle {
        color: fileDetailsPage.backgroundColor
        visible: root.backgroundsVisible
    }

    initialItem: FileDetailsPage {
        id: fileDetailsPage
        width: root.width
        height: root.height
        backgroundsVisible: root.backgroundsVisible
        rootStackView: root
        onCloseButtonClicked: root.closeButtonClicked()
    }
}
