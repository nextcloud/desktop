/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Window

import Style

// Shows the preview of a file, and the system icon of its type until the preview has loaded or when there is none.
Item {
    id: root

    property string iconSource: ""
    property string thumbnailSource: ""

    // The image provider finishes with an empty image when the server has no preview
    readonly property bool showsThumbnail: thumbnailImage.status === Image.Ready && thumbnailImage.implicitWidth > 0
    readonly property int pixelSize: Math.ceil(Math.max(width, height) * Screen.devicePixelRatio)

    implicitWidth: Style.fileDetailsThumbnailSize
    implicitHeight: Style.fileDetailsThumbnailSize

    Accessible.ignored: true

    Image {
        id: iconImage
        objectName: "fileDetailsIconImage"

        anchors.fill: parent
        source: root.iconSource
        sourceSize.width: root.pixelSize
        sourceSize.height: root.pixelSize
        fillMode: Image.PreserveAspectFit
        smooth: true
        visible: !root.showsThumbnail
    }

    Image {
        id: thumbnailImage
        objectName: "fileDetailsThumbnailImage"

        anchors.fill: parent
        cache: false
        source: root.thumbnailSource
        sourceSize.width: root.pixelSize
        sourceSize.height: root.pixelSize
        fillMode: Image.PreserveAspectFit
        asynchronous: true
        smooth: true
        visible: root.showsThumbnail
    }

    // Hairline frame around the painted preview, so white pages stand out from the window like in Finder
    Rectangle {
        x: thumbnailImage.x + (thumbnailImage.width - thumbnailImage.paintedWidth) / 2
        y: thumbnailImage.y + (thumbnailImage.height - thumbnailImage.paintedHeight) / 2
        width: thumbnailImage.paintedWidth
        height: thumbnailImage.paintedHeight
        color: "transparent"
        border.width: Style.normalBorderWidth
        border.color: Qt.alpha(palette.windowText, Style.separatorOpacity)
        visible: root.showsThumbnail
    }
}
