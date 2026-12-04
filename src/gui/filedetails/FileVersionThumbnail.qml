/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Window
import QtQuick.Effects

import Style

// The server's preview of a file version, or the file type icon while there is none
Item {
    id: root

    property string previewSource: ""
    property string fileIconSource: ""
    property color borderColor: "transparent"

    readonly property bool previewShown: preview.status === Image.Ready && preview.implicitWidth > 0
    readonly property size pixelSize: Qt.size(width * Screen.devicePixelRatio, height * Screen.devicePixelRatio)

    Image {
        anchors.fill: parent
        visible: !root.previewShown
        source: root.fileIconSource
        sourceSize: root.pixelSize
        fillMode: Image.PreserveAspectFit
        asynchronous: true
    }

    Image {
        id: preview
        objectName: "fileVersionPreview"

        anchors.fill: parent
        visible: false
        source: root.previewSource
        sourceSize: root.pixelSize
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        layer.enabled: true
    }

    Rectangle {
        id: mask

        anchors.fill: parent
        radius: Style.fileVersionThumbnailRadius
        visible: false
        layer.enabled: true
    }

    MultiEffect {
        anchors.fill: parent
        visible: root.previewShown
        source: preview
        maskEnabled: true
        maskSource: mask
    }

    Rectangle {
        anchors.fill: parent
        visible: root.previewShown
        radius: Style.fileVersionThumbnailRadius
        color: "transparent"
        border.color: root.borderColor
    }
}
