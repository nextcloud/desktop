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
import "../tray"

TabButton {
    id: tabButton

    property string svgCustomColorSource: ""
    // Draws the button as a text-only segment of a segmented control, like NSSegmentedControl on macOS
    property bool segmented: false

    // Lightening factor that turns the button colour into the raised segment colour; white stays white
    readonly property real selectedSegmentLightness: 2.8

    padding: Style.smallSpacing
    // Segments share one minimum width so that short labels still give comfortable click targets
    leftPadding: segmented ? Math.max(Style.standardSpacing, (Style.segmentedTabMinimumWidth - implicitContentWidth) / 2) : padding
    rightPadding: leftPadding
    topPadding: segmented ? Style.extraSmallSpacing : padding
    bottomPadding: segmented ? Style.extraSmallSpacing : padding

    background: Rectangle {
        radius: tabButton.segmented ? height / 2 : Style.slightlyRoundedButtonRadius
        color: {
            if (tabButton.segmented && tabButton.checked) {
                return Qt.lighter(palette.button, tabButton.selectedSegmentLightness);
            } else if (tabButton.segmented) {
                return tabButton.pressed ? Qt.alpha(palette.windowText, Style.separatorOpacity) : "transparent";
            }
            return tabButton.pressed ? palette.highlight : "transparent";
        }
        border.width: tabButton.segmented && tabButton.checked ? Style.normalBorderWidth : 0
        border.color: Qt.alpha(palette.shadow, Style.separatorOpacity)
    }

    contentItem: ColumnLayout {
        id: tabButtonLayout

        property var elementColors: tabButton.checked || tabButton.hovered ? palette.buttonText : palette.windowText

        // We'd like to just set the height of the Image, but this causes crashing.
        // So we use a wrapping Item and use anchors to adjust the size.
        Item {
            id: iconItem
            Layout.fillWidth: true
            Layout.fillHeight: true
            height: 20
            visible: !tabButton.segmented

            Image {
                id: iconItemImage
                anchors.fill: parent
                anchors.margins: tabButton.checked ? 0 : 2
                horizontalAlignment: Image.AlignHCenter
                verticalAlignment: Image.AlignVCenter
                fillMode: Image.PreserveAspectFit
                source: tabButton.svgCustomColorSource + "/" + tabButtonLayout.elementColors
                sourceSize.width: 32
                sourceSize.height: 32
            }
        }

        EnforcedPlainTextLabel {
            id: tabButtonLabel
            Layout.fillWidth: true
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            text: tabButton.text
            font.bold: tabButton.checked && !tabButton.segmented
        }

        Rectangle {
            FontMetrics {
                id: fontMetrics
                font.family: tabButtonLabel.font.family
                font.pixelSize: tabButtonLabel.font.pixelSize
                font.bold: true
            }

            property int textWidth: fontMetrics.boundingRect(tabButtonLabel.text).width

            Layout.fillWidth: true
            implicitWidth: textWidth + Style.standardSpacing * 2
            implicitHeight: 2
            visible: !tabButton.segmented

            color: tabButton.checked || tabButton.hovered ?  palette.highlight : palette.base
        }
    }
}
