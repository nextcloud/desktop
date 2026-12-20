/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls.Basic as Basic

import Style
import "../tray"

Basic.TabButton {
    id: tabButton

    padding: Style.extraSmallSpacing
    leftPadding: Math.max(Style.standardSpacing, (Style.segmentedTabMinimumWidth - implicitContentWidth) / 2)
    rightPadding: leftPadding

    background: Rectangle {
        radius: height / 2
        color: tabButton.checked ? tabButton.palette.base
                                 : tabButton.pressed ? Qt.alpha(palette.windowText, Style.separatorOpacity) : "transparent"
        border.width: tabButton.checked || tabButton.visualFocus ? Style.normalBorderWidth : 0
        border.color: tabButton.visualFocus ? palette.highlight : Qt.alpha(palette.shadow, Style.separatorOpacity)
    }

    contentItem: EnforcedPlainTextLabel {
        text: tabButton.text
        color: tabButton.checked ? tabButton.palette.text : tabButton.palette.windowText
        horizontalAlignment: Text.AlignHCenter
        verticalAlignment: Text.AlignVCenter
    }
}
