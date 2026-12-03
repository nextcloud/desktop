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
    required property string previewSource

    property string fileIconSource: ""
    property bool restoreEnabled: false

    readonly property bool canBeRestored: root.restoreEnabled && !root.isCurrent
    readonly property bool selected: ListView.isCurrentItem
    // Like native lists, the selection takes the accent colour only while the list has the focus.
    // The accent is used rather than the highlight, which is the lighter text selection colour on macOS.
    readonly property bool emphasized: root.selected && ListView.view !== null && ListView.view.activeFocus
    readonly property color primaryTextColor: root.emphasized ? palette.highlightedText : palette.text
    readonly property color secondaryTextColor: root.emphasized ? palette.highlightedText : palette.placeholderText
    readonly property color separatorColor: Qt.rgba(palette.text.r, palette.text.g, palette.text.b, Style.fileVersionSeparatorOpacity)

    readonly property string details: {
        const parts = [];
        if (root.sizeText !== "") {
            parts.push(root.sizeText);
        }
        if (root.author !== "") {
            //: Author of a file version, %1 is a user name or "You"
            parts.push(qsTr("by %1").arg(root.author));
        }
        return parts.join(" · ");
    }

    signal restoreRequested()

    function requestRestore() {
        if (root.canBeRestored) {
            root.restoreRequested();
        }
    }

    function select() {
        ListView.view.currentIndex = root.index;
        ListView.view.forceActiveFocus(Qt.MouseFocusReason);
    }

    function openContextMenu(x, y) {
        contextMenu.popup(root, x, y);
    }

    topPadding: Style.smallSpacing
    bottomPadding: Style.smallSpacing
    leftPadding: Style.standardSpacing
    rightPadding: Style.standardSpacing
    hoverEnabled: true
    focusPolicy: Qt.NoFocus

    Accessible.role: Accessible.ListItem
    Accessible.name: [root.modifiedText, root.label, root.isCurrent ? currentBadge.text : "", root.details].filter(part => part !== "").join(", ")
    Accessible.selected: root.selected
    Accessible.onPressAction: root.requestRestore()

    onClicked: root.select()
    onDoubleClicked: root.requestRestore()

    TapHandler {
        acceptedButtons: Qt.RightButton
        onTapped: (eventPoint) => {
            root.select();
            root.openContextMenu(eventPoint.position.x, eventPoint.position.y);
        }
    }

    Menu {
        id: contextMenu
        objectName: "fileVersionContextMenu"

        popupType: Qt.platform.os === "windows" ? Popup.Item : Popup.Native

        MenuItem {
            text: qsTr("Restore…")
            enabled: root.canBeRestored
            onTriggered: root.restoreRequested()
        }
    }

    background: Item {
        Rectangle {
            anchors.fill: parent
            anchors.leftMargin: Style.smallSpacing
            anchors.rightMargin: Style.smallSpacing
            radius: Style.halfTrayWindowRadius
            color: root.emphasized ? palette.accent
                 : root.selected ? Qt.rgba(palette.text.r, palette.text.g, palette.text.b, Style.fileVersionUnfocusedSelectionOpacity)
                 : root.hovered ? Qt.rgba(palette.text.r, palette.text.g, palette.text.b, Style.fileVersionHoverOpacity)
                 : "transparent"
        }

        Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: root.leftPadding + Style.fileVersionThumbnailSize + Style.standardSpacing
            anchors.rightMargin: root.rightPadding
            height: Style.trayWindowBorderWidth
            color: root.separatorColor
            // Hidden next to the selection, whose rounded shape needs no separator
            visible: root.ListView.view !== null && root.index < root.ListView.view.count - 1
                     && !root.selected && root.ListView.view.currentIndex !== root.index + 1
        }
    }

    contentItem: RowLayout {
        spacing: Style.standardSpacing

        FileVersionThumbnail {
            Layout.preferredWidth: Style.fileVersionThumbnailSize
            Layout.preferredHeight: Style.fileVersionThumbnailSize
            previewSource: root.previewSource
            fileIconSource: root.fileIconSource
            borderColor: root.separatorColor
        }

        ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.extraSmallSpacing

            RowLayout {
                Layout.fillWidth: true
                spacing: Style.smallSpacing

                // Rounded up, as the layout rounds widths to whole pixels and the text would be elided otherwise
                EnforcedPlainTextLabel {
                    Layout.fillWidth: true
                    Layout.maximumWidth: Math.ceil(implicitWidth)
                    text: root.modifiedText
                    color: root.primaryTextColor
                    elide: Text.ElideRight
                }

                // A label the user gave the version, shown as a subtle tag
                EnforcedPlainTextLabel {
                    Layout.fillWidth: true
                    Layout.maximumWidth: Math.ceil(implicitWidth)
                    visible: text !== ""
                    text: root.label
                    color: root.primaryTextColor
                    font.pixelSize: Style.subLinePixelSize
                    elide: Text.ElideRight
                    leftPadding: Style.fileVersionTagPadding
                    rightPadding: Style.fileVersionTagPadding
                    topPadding: Style.extraExtraSmallSpacing
                    bottomPadding: Style.extraExtraSmallSpacing
                    background: Rectangle {
                        radius: height / 2
                        color: Qt.rgba(root.primaryTextColor.r, root.primaryTextColor.g, root.primaryTextColor.b, Style.fileVersionTagOpacity)
                    }
                }

                Item {
                    Layout.fillWidth: true
                }
            }

            EnforcedPlainTextLabel {
                Layout.fillWidth: true
                visible: text !== ""
                text: root.details
                font.pixelSize: Style.subLinePixelSize
                color: root.secondaryTextColor
                elide: Text.ElideRight
            }
        }

        EnforcedPlainTextLabel {
            id: currentBadge

            readonly property color badgeColor: root.emphasized ? palette.highlightedText : palette.accent

            visible: root.isCurrent
            text: qsTr("Current version")
            color: currentBadge.badgeColor
            font.pixelSize: Style.subLinePixelSize
            font.weight: Font.Medium
            leftPadding: Style.fileVersionTagPadding
            rightPadding: Style.fileVersionTagPadding
            topPadding: Style.extraExtraSmallSpacing
            bottomPadding: Style.extraExtraSmallSpacing
            background: Rectangle {
                radius: height / 2
                color: Qt.rgba(currentBadge.badgeColor.r, currentBadge.badgeColor.g, currentBadge.badgeColor.b, Style.fileVersionBadgeOpacity)
            }
        }

        Button {
            objectName: "fileVersionRestoreButton"
            visible: root.canBeRestored && (root.hovered || root.selected)
            focusPolicy: Qt.NoFocus
            text: qsTr("Restore…")
            //: Accessible name of a button, %1 is the date of a file version, e.g. "Yesterday, 12:20 PM"
            Accessible.name: qsTr("Restore version from %1").arg(root.modifiedText)
            onClicked: root.restoreRequested()
        }
    }
}
