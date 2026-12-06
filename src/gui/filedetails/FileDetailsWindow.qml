/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Window
import QtQuick.Layouts
import QtQuick.Controls

import com.nextcloud.desktopclient
import Style

ApplicationWindow {
    id: root

    property var accountState
    property var providerItem: null
    property string localPath: ""

    LayoutMirroring.enabled: Application.layoutDirection === Qt.RightToLeft
    LayoutMirroring.childrenInherit: true

    width: 400
    height: 500
    minimumWidth: 300
    minimumHeight: 300

    //: %1 is the file name. %2 is the application window title, for example "Nextcloud".
    title: qsTr("File details of %1 · %2").arg(fileDetailsPage.fileDetails.name).arg(Systray.windowTitle)

    Shortcut {
        sequences: [StandardKey.Close, StandardKey.Cancel]
        onActivated: root.close()
    }

    FileDetailsView {
        id: fileDetailsPage
        anchors.fill: parent
        accountState: root.accountState
        providerItem: root.providerItem
        localPath: root.localPath
    }
}
