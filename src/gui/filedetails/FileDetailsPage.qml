/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import QtQuick.Controls
import QtQuick.Controls.Basic as Basic

import com.nextcloud.desktopclient
import Style
import "../tray"

Page {
    id: root
    objectName: "fileDetailsPage"

    signal closeButtonClicked

    property var accountState: ({})
    property string localPath: ""

    // Pad the header and rows individually so the swipe area spans the window.
    property int intendedPadding: Style.standardSpacing * 2
    property int iconSize: 32
    property StackView rootStackView: StackView {}
    property bool showCloseButton: false
    property bool backgroundsVisible: true
    property color accentColor: Style.ncBlue

    property FileDetails fileDetails: FileDetails {
        localPath: root.localPath
    }

    Connections {
        target: Systray
        function onShowFileDetailsPage(fileLocalPath, page) {
            if (fileLocalPath !== root.localPath || (page === Systray.FileDetailsPage.Sharing && !root.fileDetails.sharingAvailable)) {
                return
            }
            viewBar.setCurrentIndex(page)
        }
    }

    topPadding: intendedPadding
    bottomPadding: intendedPadding

    background: Rectangle {
        color: palette.window
        visible: root.backgroundsVisible
    }

    header: ColumnLayout {
        spacing: root.intendedPadding

        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: root.topPadding
            Layout.leftMargin: root.intendedPadding
            Layout.rightMargin: root.intendedPadding

            spacing: root.intendedPadding

            FileDetailsThumbnail {
                Layout.alignment: Qt.AlignVCenter

                iconSource: root.fileDetails.iconUrl
                thumbnailSource: root.fileDetails.thumbnailUrl
            }

            ColumnLayout {
                id: headerTextLayout

                readonly property color secondaryTextColor: Qt.alpha(root.palette.windowText, Style.secondaryTextOpacity)

                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter

                spacing: Style.extraSmallSpacing

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true

                    text: root.fileDetails.name
                    color: palette.windowText
                    font.pointSize: Style.subheaderFontPtSize
                    font.bold: true
                    wrapMode: Text.Wrap
                }

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true

                    text: `${root.fileDetails.sizeString} · ${root.fileDetails.lastChangedString}`
                    color: headerTextLayout.secondaryTextColor
                    wrapMode: Text.Wrap
                }

                EnforcedPlainTextLabel {
                    objectName: "fileDetailsSyncStatus"

                    Layout.fillWidth: true

                    text: root.fileDetails.syncStatusString
                    color: headerTextLayout.secondaryTextColor
                    wrapMode: Text.Wrap
                    visible: text !== ""
                }

                EnforcedPlainTextLabel {
                    Layout.fillWidth: true

                    text: root.fileDetails.lockExpireString
                    color: headerTextLayout.secondaryTextColor
                    wrapMode: Text.Wrap
                    visible: text !== ""
                }

                Row {
                    id: tagRow

                    Layout.fillWidth: true
                    Layout.topMargin: Style.extraSmallSpacing

                    visible: overflowTag.totalFileTags > 0

                    Repeater {
                        id: tagRepeater

                        readonly property var fileTagModel: root.fileDetails.fileTagModel
                        readonly property int maxTags: 3

                        model: fileTagModel
                        delegate: FileTag {
                            readonly property int availableLayoutSpace: tagRow.width - tagRow.spacing - overflowTag.width
                            readonly property int maxWidth: (availableLayoutSpace / tagRepeater.maxTags) - tagRow.spacing

                            width: Math.min(maxWidth, implicitWidth)
                            text: model.display
                        }

                        onFileTagModelChanged: {
                            if (fileTagModel) {
                                fileTagModel.maxTags = maxTags
                            }
                        }
                    }

                    FileTag {
                        id: overflowTag

                        readonly property int totalFileTags: tagRepeater.fileTagModel?.totalTags ?? 0

                        visible: totalFileTags > tagRepeater.maxTags
                        text: "+" + String(totalFileTags - tagRepeater.maxTags)

                        HoverHandler {
                            id: hoverHandler
                        }

                        ToolTip {
                            popupType: Qt.platform.os === "windows" ? Popup.Item : Popup.Native
                            visible: hoverHandler.hovered
                            text: tagRepeater.fileTagModel?.overflowTagsString ?? ""
                        }
                    }
                }
            }

            Button {
                Layout.preferredWidth: Style.activityListButtonWidth
                Layout.preferredHeight: Style.activityListButtonHeight
                Layout.alignment: Qt.AlignHCenter | Qt.AlignVCenter

                icon.source: "image://svgimage-custom-color/clear.svg" + "/" + palette.buttonText
                icon.width: Style.activityListButtonIconSize
                icon.height: Style.activityListButtonIconSize
                visible: root.showCloseButton
                onClicked: root.closeButtonClicked()
            }
        }

        Basic.TabBar {
            id: viewBar
            currentIndex: swipeView.currentIndex

            Layout.leftMargin: root.intendedPadding
            Layout.rightMargin: root.intendedPadding
            Layout.alignment: Qt.AlignHCenter

            padding: Style.extraSmallSpacing
            spacing: 0
            background: Rectangle {
                radius: height / 2
                color: Qt.tint(palette.window, Qt.alpha(palette.windowText, Style.separatorOpacity))
            }

            NCTabButton {
                objectName: "fileDetailsActivityTab"
                //: Name of the Activity feature.
                text: qsTr("Activity")
            }

            NCTabButton {
                objectName: "fileDetailsSharingTab"
                width: visible ? implicitWidth : 0
                height: visible ? implicitHeight : 0
                //: Name of the Sharing feature.
                text: qsTr("Sharing")
                visible: root.fileDetails.sharingAvailable
            }
        }
    }

    SwipeView {
        id: swipeView
        objectName: "fileDetailsSwipeView"

        anchors.fill: parent
        clip: true
        currentIndex: viewBar.currentIndex
        interactive: root.fileDetails.sharingAvailable

        FileActivityView {
            accountState: root.accountState
            localPath: root.localPath
            iconSize: root.iconSize
        }

        Loader {
            active: root.fileDetails.sharingAvailable

            sourceComponent: ShareView {
                accountState: root.accountState
                localPath: root.localPath
                fileDetails: root.fileDetails
                horizontalPadding: root.intendedPadding
                iconSize: root.iconSize
                rootStackView: root.rootStackView
                backgroundsVisible: root.backgroundsVisible
                accentColor: root.accentColor
            }
        }
    }
}
