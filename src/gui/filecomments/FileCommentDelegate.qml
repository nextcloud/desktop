/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import Style
import "../tray"

Rectangle {
    id: root

    required property string author
    required property string message
    required property string timeAgo
    required property bool isUnread
    required property bool mentionsCurrentUser

    implicitHeight: content.implicitHeight + 2 * Style.wizardTextInputVerticalPadding
    radius: Style.mediumRoundedButtonRadius
    color: mentionsCurrentUser ? Style.wizardSelectedBackground : Style.wizardRowBackground
    border.width: 1
    border.color: mentionsCurrentUser ? Style.wizardSelectedBorder : Style.wizardRowBorder

    Accessible.role: Accessible.ListItem
    //: Accessible description of a comment. %1 is the author, %2 when it was written (e.g. "2 hours ago"), %3 the comment text
    Accessible.name: qsTr("%1, %2: %3").arg(author).arg(timeAgo).arg(message)
    Accessible.description: [isUnread ? qsTr("Unread") : "", mentionsCurrentUser ? qsTr("Mentions you") : ""].filter(text => text !== "").join(", ")

    ColumnLayout {
        id: content

        anchors.fill: parent
        anchors.leftMargin: Style.wizardTextInputHorizontalPadding
        anchors.rightMargin: Style.wizardTextInputHorizontalPadding
        anchors.topMargin: Style.wizardTextInputVerticalPadding
        anchors.bottomMargin: Style.wizardTextInputVerticalPadding
        spacing: Style.smallSpacing

        RowLayout {
            Layout.fillWidth: true
            spacing: Style.smallSpacing

            EnforcedPlainTextLabel {
                Layout.fillWidth: true
                text: root.author
                color: Style.wizardPrimaryText
                font.bold: true
                elide: Text.ElideRight
            }

            EnforcedPlainTextLabel {
                objectName: "unreadLabel"
                visible: root.isUnread
                text: qsTr("New")
                color: Style.wizardRadioAccent
                font.bold: true
            }

            EnforcedPlainTextLabel {
                objectName: "mentionLabel"
                visible: root.mentionsCurrentUser
                text: qsTr("Mentions you")
                color: Style.wizardRadioAccent
            }

            EnforcedPlainTextLabel {
                text: root.timeAgo
                color: Style.wizardSecondaryText
            }
        }

        EnforcedPlainTextLabel {
            objectName: "messageLabel"
            Layout.fillWidth: true
            text: root.message
            color: Style.wizardPrimaryText
            wrapMode: Text.Wrap
        }
    }
}
