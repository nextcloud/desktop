/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

import Style
import "../tray"

ItemDelegate {
    id: root

    required property int index
    required property string modifiedText
    required property string sizeText
    required property string author
    required property string label
    required property bool isCurrent

    property bool restoreEnabled: false

    signal restoreRequested(int row, string versionDate)

    readonly property string details: {
        const parts = [];
        if (root.label !== "") {
            parts.push(root.modifiedText);
        }
        if (root.sizeText !== "") {
            parts.push(root.sizeText);
        }
        if (root.author !== "") {
            //: Author of a file version, %1 is a user name or "You"
            parts.push(qsTr("by %1").arg(root.author));
        }
        return parts.join(" · ");
    }

    padding: Style.smallSpacing
    hoverEnabled: true

    Accessible.role: Accessible.ListItem
    Accessible.name: (root.label !== "" ? root.label : root.modifiedText) + (root.details !== "" ? ", " + root.details : "")

    contentItem: RowLayout {
        spacing: Style.standardSpacing

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.extraSmallSpacing

            RowLayout {
                Layout.fillWidth: true
                spacing: Style.smallSpacing

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true
                    text: root.label !== "" ? root.label : root.modifiedText
                    font.bold: root.isCurrent
                    elide: Text.ElideRight
                }

                EnforcedPlainTextLabel {
                    visible: root.isCurrent
                    text: qsTr("Current version")
                    color: palette.placeholderText
                }
            }

            EnforcedPlainTextLabel {
                Layout.fillWidth: true
                visible: text !== ""
                text: root.details
                font.pixelSize: Style.subLinePixelSize
                color: palette.placeholderText
                elide: Text.ElideRight
            }
        }

        Button {
            visible: !root.isCurrent
            enabled: root.restoreEnabled
            text: qsTr("Restore")
            //: Accessible name of a button, %1 is the date and time of a file version
            Accessible.name: qsTr("Restore version from %1").arg(root.modifiedText)
            onClicked: root.restoreRequested(root.index, root.modifiedText)
        }
    }
}
