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
    property var providerItem: null
    property string localPath: ""

    // We want the SwipeView to "spill" over the edges of the window to really
    // make it look nice. If we apply page-wide padding, however, the swipe
    // contents only go as far as the page contents, clipped by the padding.
    // This property reflects the padding we intend to display, but not the real
    // padding, which we have to apply selectively to achieve our desired effect.
    property int intendedPadding: Style.standardSpacing * 2
    property int iconSize: 32
    property StackView rootStackView: StackView {}
    property bool showCloseButton: false
    property bool backgroundsVisible: true
    property color accentColor: Style.ncBlue
    // On macOS the window background continues the title bar, like in Finder's Get Info window
    readonly property color backgroundColor: Qt.platform.os === "osx" ? palette.window : palette.base

    property FileDetails fileDetails: FileDetails {
        id: fileDetails
        localPath: root.providerItem ? "" : root.localPath
        Component.onCompleted: {
            if (root.providerItem) {
                setProviderItem(root.accountState, root.providerItem)
            }
        }
    }

    Connections {
        target: Systray
        function onShowFileDetailsPage(fileLocalPath, page) {
            if (!root.fileDetails.sharingAvailable && page == Systray.FileDetailsPage.Sharing) {
                return;
            }

            if (fileLocalPath === root.localPath) {
                switch(page) {
                case Systray.FileDetailsPage.Activity:
                    swipeView.currentIndex = fileActivityView.swipeIndex;
                    break;
                case Systray.FileDetailsPage.Sharing:
                    swipeView.currentIndex = shareViewLoader.swipeIndex;
                    if (root.providerItem && shareViewLoader.item) {
                        shareViewLoader.item.retryProviderLookup()
                    }
                    break;
                }
            }
        }
    }

    topPadding: intendedPadding
    bottomPadding: intendedPadding

    background: Rectangle {
        color: root.backgroundColor
        visible: root.backgroundsVisible
    }

    header: ColumnLayout {
        spacing: root.intendedPadding

        RowLayout {
            id: headerRowLayout

            Layout.fillWidth: true
            Layout.topMargin: root.topPadding
            Layout.leftMargin: root.intendedPadding
            Layout.rightMargin: root.intendedPadding

            spacing: root.intendedPadding

            FileDetailsThumbnail {
                id: fileIcon

                Layout.preferredWidth: Style.fileDetailsThumbnailSize
                Layout.preferredHeight: Style.fileDetailsThumbnailSize
                Layout.alignment: Qt.AlignVCenter

                iconSource: root.fileDetails.iconUrl
                thumbnailSource: root.fileDetails.thumbnailUrl
            }

            ColumnLayout {
                id: headerTextLayout

                readonly property bool showFileLockedString: root.fileDetails.lockExpireString !== ""
                readonly property color secondaryTextColor: Qt.alpha(Qt.platform.os === "osx" ? root.palette.windowText : root.palette.text, Style.fileDetailsSecondaryTextOpacity)

                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter

                spacing: Style.extraSmallSpacing

                EnforcedPlainTextLabel {
                    id: fileNameLabel

                    Layout.fillWidth: true

                    text: root.fileDetails.name
                    font.pointSize: Style.subheaderFontPtSize
                    font.bold: true
                    wrapMode: Text.Wrap
                }

                EnforcedPlainTextLabel {
                    id: fileDetailsLabel

                    Layout.fillWidth: true

                    text: `${root.fileDetails.sizeString} · ${root.fileDetails.lastChangedString}`
                    color: headerTextLayout.secondaryTextColor
                    wrapMode: Text.Wrap
                }

                EnforcedPlainTextLabel {
                    id: syncStatusLabel
                    objectName: "fileDetailsSyncStatus"

                    Layout.fillWidth: true

                    text: root.fileDetails.syncStatusString
                    color: headerTextLayout.secondaryTextColor
                    wrapMode: Text.Wrap
                    visible: text !== ""
                }

                EnforcedPlainTextLabel {
                    id: fileLockedLabel

                    Layout.fillWidth: true

                    text: root.fileDetails.lockExpireString
                    color: headerTextLayout.secondaryTextColor
                    wrapMode: Text.Wrap
                    visible: headerTextLayout.showFileLockedString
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
                        readonly property int maxFileTags: tagRepeater.maxTags

                        visible: totalFileTags > maxFileTags
                        text: "+" + String(totalFileTags - maxFileTags)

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
                id: closeButton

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
            objectName: "fileDetailsViewBar"

            readonly property color trackColor: Qt.tint(palette.window, Qt.alpha(palette.windowText, Style.separatorOpacity))

            Layout.leftMargin: root.intendedPadding
            Layout.rightMargin: root.intendedPadding
            Layout.alignment: Qt.AlignHCenter

            padding: Style.extraSmallSpacing
            spacing: 0
            background: Rectangle {
                radius: height / 2
                color: viewBar.trackColor
            }

            NCTabButton {
                objectName: "fileDetailsActivityTab"
                //: Name of the Activity feature.
                text: qsTr("Activity")
                checked: swipeView.currentIndex === fileActivityView.swipeIndex
                onClicked: swipeView.currentIndex = fileActivityView.swipeIndex
            }

            NCTabButton {
                objectName: "fileDetailsSharingTab"
                width: visible ? implicitWidth : 0
                height: visible ? implicitHeight : 0
                //: Name of the Sharing feature.
                text: qsTr("Sharing")
                checked: swipeView.currentIndex === shareViewLoader.swipeIndex
                onClicked: swipeView.currentIndex = shareViewLoader.swipeIndex
                visible: root.fileDetails.sharingAvailable
            }
        }
    }

    SwipeView {
        id: swipeView
        objectName: "fileDetailsSwipeView"

        anchors.fill: parent
        clip: true

        FileActivityView {
            id: fileActivityView

            readonly property int swipeIndex: SwipeView.index

            delegateHorizontalPadding: root.intendedPadding
            systemListStyle: true

            accountState: root.accountState
            providerFileId: root.providerItem ? root.providerItem.fileId : ""
            localPath: root.providerItem ? "" : root.localPath
            iconSize: root.iconSize
        }

        Loader {
            id: shareViewLoader

            readonly property int swipeIndex: SwipeView.index

            width: swipeView.width
            height: swipeView.height
            active: root.fileDetails.sharingAvailable

            sourceComponent: ShareView {
                id: shareView

                anchors.fill: parent

                accountState: root.accountState
                providerItem: root.providerItem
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
