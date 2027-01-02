// SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later
pragma Singleton

import QtQuick

import com.nextcloud.desktopclient

QtObject {
    readonly property int pixelSize: fontMetrics.font.pixelSize
    readonly property bool darkMode: Theme.darkMode

    // Colors
    readonly property color ncBlue: Theme.wizardHeaderBackgroundColor
    readonly property color ncHeaderTextColor: Theme.wizardHeaderTitleColor
    readonly property color accentColor: UserModel.currentUser ? UserModel.currentUser.accentColor : ncBlue

    readonly property color currentUserHeaderColor: UserModel.currentUser ? UserModel.currentUser.headerColor : ncBlue
    readonly property color currentUserHeaderTextColor: UserModel.currentUser ? UserModel.currentUser.headerTextColor : ncHeaderTextColor
    readonly property color adjustedCurrentUserHeaderColor: Theme.darkMode ? Qt.lighter(currentUserHeaderColor, 2)
                                                                           : Qt.darker(currentUserHeaderColor, 1.5)

    // Account wizard colors
    readonly property color wizardWindowBackground: darkMode ? "#202124" : "#ffffff"
    readonly property color wizardPrimaryText: darkMode ? "#f1f3f4" : "#111111"
    readonly property color wizardSecondaryText: darkMode ? Qt.rgba(1, 1, 1, 0.68) : Qt.rgba(0, 0, 0, 0.62)
    readonly property color wizardPlaceholderText: darkMode ? Qt.rgba(1, 1, 1, 0.50) : Qt.rgba(0, 0, 0, 0.50)
    readonly property color wizardDisabledText: "#8a949c"
    readonly property color wizardFieldBackground: darkMode ? "#292a2d" : "#ffffff"
    readonly property color wizardFieldBorder: darkMode ? Qt.rgba(1, 1, 1, 0.24) : Qt.rgba(0, 0, 0, 0.24)
    readonly property color wizardRowBackground: darkMode ? "#292d30" : "#f5f8fa"
    readonly property color wizardRowBorder: darkMode ? "#3c454c" : "#e1e8ee"
    readonly property color wizardRowDisabledBackground: darkMode ? "#252729" : "#fafafa"
    readonly property color wizardRowDisabledBorder: darkMode ? "#343a3f" : "#edf1f4"
    readonly property color wizardSelectedBackground: darkMode ? "#263b4a" : "#eef5fb"
    readonly property color wizardSelectedBorder: darkMode ? "#365b73" : "#d8e7f1"
    readonly property color wizardRadioAccent: darkMode ? "#4da3d4" : "#0076b5"
    readonly property color wizardRadioDisabled: darkMode ? "#65727a" : "#b7c0c7"
    readonly property color wizardSecondaryButtonBackground: darkMode ? "#303b43" : "#e7eef4"
    readonly property color wizardSecondaryButtonPressed: darkMode ? "#394852" : "#dce8f0"
    readonly property color wizardSecondaryButtonBorder: darkMode ? "#4a5963" : "#d5e0e7"
    readonly property color wizardDisabledButtonBackground: darkMode ? "#292f33" : "#eef3f7"
    readonly property color wizardDisabledButtonBorder: darkMode ? "#39434a" : "#dde7ee"
    readonly property color wizardPrimaryButtonBackground: "#2b659a"
    readonly property color wizardPrimaryButtonPressed: "#245783"
    readonly property color wizardWarningBorder: darkMode ? "#d99832" : "#b36b00"
    readonly property color wizardWarningText: darkMode ? "#f2b84b" : "#8a5200"
    readonly property color wizardErrorBorder: darkMode ? "#e06c75" : "#d84b4b"
    readonly property color wizardErrorText: darkMode ? "#ff7b86" : "#b00020"
    readonly property color wizardAvatarPlaceholder: darkMode ? "#3b464d" : "#dfe8ee"
    readonly property color wizardSelectedText: "#ffffff"
    readonly property color listItemHoverBackground: darkMode ? "#3a3a3a" : "#f2f2f2"

    // ErrorBox colors
    readonly property color errorBoxBackgroundColor: Qt.rgba(0.89, 0.18, 0.18, 1)
    readonly property int errorBoxStripeWidth: 4

    // InfoBox colors
    readonly property color infoBoxBackgroundColor: Qt.rgba(0, 0.51, 0.79, 0.1)
    readonly property int infoBoxBorderWidth: 1
    readonly property color infoBoxBorderColor: Qt.rgba(0, 0.51, 0.79, 1)

    // Fonts
    // We are using pixel size because this is cross platform comparable, point size isn't
    readonly property int topLinePixelSize: pixelSize
    readonly property int subLinePixelSize: topLinePixelSize - 2
    readonly property int defaultFontPtSize: fontMetrics.font.pointSize
    readonly property int subheaderFontPtSize: defaultFontPtSize + 2
    readonly property int headerFontPtSize: defaultFontPtSize + 4
    readonly property int titleFontPtSize: defaultFontPtSize + 8

    // Dimensions and sizes
    property int trayWindowWidth: variableSize(400)
    // text input and main windows radius
    property int trayWindowRadius: 10
    // dropdown menus radius
    property int halfTrayWindowRadius: 5
    property int trayWindowBorderWidth: variableSize(1)
    property int trayWindowHeaderHeight: variableSize(50)
    property int trayHorizontalMargin: 10
    property int trayModalWidth: 380
    property int trayModalHeight: 490
    property int trayAccountPopupWidth: variableSize(300)
    property int trayAccountActionsMenuWidth: variableSize(340)
    property int trayAccountAppsMenuWidth: variableSize(220)
    property int trayNotificationActionsMenuWidth: variableSize(160)
    property int trayAccountPopupRowHeight: variableSize(44)
    property int trayAccountPopupTopPadding: 4
    property int trayAccountPopupActionHeight: variableSize(26)
    property int trayAccountPopupPreviewActionHeight: variableSize(52)
    property int trayAccountPopupDetailedPreviewActionHeight: variableSize(58)
    property int trayAccountPopupCompactSeparatorHeight: variableSize(5)
    property int trayAccountPopupActionVerticalPadding: 8
    property int trayAccountPopupAvatarSize: variableSize(30)
    property int trayAccountPopupHoverMargin: 5
    property int trayAccountPopupAccountHoverVerticalMargin: 4
    property int trayAccountPopupHoverRadius: 5
    property int trayAccountPopupRowPadding: 12
    property int trayAccountPopupRowSpacing: 10
    property real trayAccountPopupRowHoverOpacity: 0.07
    property int trayAccountPopupHoverAnimationDuration: 80
    property int trayAccountPopupPrimaryFontSize: topLinePixelSize
    property int trayAccountPopupSecondaryFontSize: subLinePixelSize
    property int trayAccountPopupChevronFontSize: 18
    property int trayAccountPopupSyncIconSize: 16
    property int filesActionsWidth: 380
    property int filesActionsHeight: 350
    property int trayListItemIconSize: accountAvatarSize
    property real thumbnailImageSizeReduction: 0.2  // We reserve some space within the thumbnail "item", here about 20%.
                                                    // This is because we need to also add the added/modified icon and we
                                                    // want them to fit within the general icon size. We also need to know
                                                    // this amount to properly center the sync status icon to the thumbnail
                                                    // images, which will work so long as the thumbnails are left aligned

    property int standardSpacing: trayHorizontalMargin
    property int smallSpacing: 5
    property int extraSmallSpacing: 2
    property int extraExtraSmallSpacing: 1

    property int iconButtonWidth: 36
    property int standardPrimaryButtonHeight: 40
    readonly property int smallIconSize: 16
    readonly property int extraSmallIconSize: 8

    readonly property int wizardWindowMargin: 24
    readonly property int wizardWindowTopMargin: standardSpacing
    readonly property int wizardFooterButtonHeight: iconButtonWidth
    readonly property int wizardButtonHorizontalPadding: 18
    readonly property int wizardButtonContentSpacing: 6
    readonly property int wizardButtonFontPixelSize: pixelSize + 3
    readonly property int wizardInlineButtonMinimumWidth: 96
    readonly property int wizardChipButtonHeight: variableSize(26)
    readonly property int wizardMenuItemHorizontalPadding: wizardSectionSpacing
    readonly property int wizardFooterSpacing: trayAccountPopupActionVerticalPadding
    readonly property int wizardSectionSpacing: trayAccountPopupRowPadding
    readonly property int wizardDialogMaximumWidth: 420
    readonly property int wizardDialogSpacing: wizardSectionSpacing + extraSmallSpacing
    readonly property int wizardDialogRadius: wizardSectionSpacing
    readonly property int wizardBodyFontPixelSize: pixelSize + extraSmallSpacing
    readonly property int wizardTextInputHorizontalPadding: trayAccountPopupRowPadding
    readonly property int wizardTextInputVerticalPadding: trayAccountPopupActionVerticalPadding
    readonly property int wizardTextInputRadius: mediumRoundedButtonRadius
    readonly property int wizardTextAreaHeight: standardPrimaryButtonHeight + wizardSectionSpacing + wizardSectionSpacing
    readonly property int wizardHeaderSpacing: trayAccountPopupActionVerticalPadding
    readonly property int wizardHeaderRowSpacing: trayAccountPopupRowSpacing
    readonly property int wizardHeaderLabelSpacing: extraExtraSmallSpacing
    readonly property int wizardHeaderAvatarSize: trayAccountPopupAvatarSize
    readonly property int wizardHeaderTitleFontPixelSize: pixelSize + trayAccountPopupActionVerticalPadding
    readonly property int wizardHeaderAccountNameFontPixelSize: topLinePixelSize
    readonly property int wizardHeaderAccountServerFontPixelSize: subLinePixelSize
    readonly property int wizardStandaloneWindowMinimumWidth: 520
    readonly property int wizardStandaloneWindowMinimumHeight: 420
    readonly property int dialogWidth: 600
    readonly property int accountWizardWidth: 720
    readonly property int compactDialogHeight: 420
    readonly property int accountWizardSyncOptionsHeight: 520

    // Sharing dialog
    readonly property int sharingDialogWidth: 720
    readonly property int sharingDialogHeight: 500
    readonly property int sharingDialogWindowMargin: 2 * standardSpacing
    readonly property int sharingDialogPaneHeaderHeight: iconButtonWidth
    readonly property int sharingDialogShareListMaximumHeight: 3 * sharingDialogPaneHeaderHeight
    readonly property int sharingDialogSidebarMinimumWidth: sharingDialogWidth / 4
    readonly property int sharingDialogSidebarPreferredWidth: sharingDialogWidth / 3
    readonly property int sharingDialogSidebarMaximumWidth: sharingDialogWidth / 2

    readonly property int activitiesWindowWidth: 680
    readonly property int activitiesWindowHeight: 700
    readonly property int searchWindowWidth: 640
    readonly property int searchWindowHeight: 670
    readonly property int userStatusWindowWidth: 560
    readonly property int userStatusWindowHeight: 700
    readonly property int userStatusWindowMinimumHeight: 560

    // Assistant
    readonly property int assistantWindowWidth: searchWindowWidth
    readonly property color assistantConfirmationBackground: darkMode ? "#203d4b" : "#d9f0f7"
    readonly property color assistantActionCardBackground: darkMode ? "#2b4856" : "#c8e3ed"
    readonly property int assistantConfirmationAccentWidth: 4
    readonly property int assistantActionDetailsMaximumHeight: 180
    readonly property int assistantWindowHeight: searchWindowHeight
    readonly property color assistantSelectionGradientStart: "#40519a"
    readonly property color assistantSelectionGradientEnd: "#a84fc4"
    readonly property int assistantTaskTypeSelectorHeight: 42
    readonly property int assistantConversationPickerLeftPadding: wizardSectionSpacing
    readonly property int assistantConversationPickerRightPadding: standardPrimaryButtonHeight
    readonly property int assistantControlFontPixelSize: pixelSize + 3
    readonly property int assistantPopupPadding: 4
    readonly property int assistantConversationRowHeight: 32
    readonly property int assistantConversationFontPixelSize: pixelSize + 1
    readonly property int assistantConversationDeleteIconSize: 20
    readonly property int assistantConversationMaximumVisibleItems: 6
    readonly property int assistantExpandedIndicatorRotation: 180
    readonly property real assistantDisabledOpacity: 0.45
    readonly property real assistantMessageMaximumWidthRatio: 0.78
    readonly property int assistantConversationTitleMaximumLength: 80
    readonly property int assistantAttachmentPreviewSize: 320
    readonly property int assistantMessageMinimumWidth: 120
    readonly property int assistantMessageTextWidthPadding: wizardWindowMargin
    readonly property int assistantEmptyStateMaximumWidth: 360

    property int minActivityHeight: variableSize(32)

    property int minimumScrollBarWidth: 12
    property real minimumScrollBarThumbSize: 0
    property int currentAccountButtonRadius: 2

    property int normalBorderWidth: 1
    property int thickBorderWidth: 2
    property int veryRoundedButtonRadius: 100
    property int mediumRoundedButtonRadius: 8
    property int slightlyRoundedButtonRadius: 5
    property double hoverOpacity: 0.7

    property url stateOnlineImageSource: Theme.stateOnlineImageSource
    property url stateOfflineImageSource: Theme.stateOfflineImageSource

    property int accountAvatarSize: (trayWindowHeaderHeight - 16)
    property int accountAvatarStateIndicatorSize: 16
    property int folderStateIndicatorSize: 16
    property int accountLabelWidth: 128

    property int trayFoldersMenuButtonStateIndicatorBottomOffset: 5

    property int activityListButtonWidth: 42
    property int activityListButtonHeight: 32
    property int activityListButtonIconSize: 18
    property int minimumActivityItemHeight: 24

    readonly property int fileDetailsThumbnailSize: 64
    readonly property int segmentedTabMinimumWidth: 96
    // The small system font, e.g. 11 pt next to the regular 13 pt on macOS
    readonly property int smallFontPtSize: defaultFontPtSize - 2

    property int talkReplyTextFieldPreferredHeight: 34
    property int talkReplyTextFieldPreferredWidth: 250

    property int activityItemActionPrimaryButtonMinWidth: 100
    property int activityItemActionSecondaryButtonMinWidth: 80

    property int callNotificationPrimaryButtonMinWidth: 100
    property int callNotificationPrimaryButtonMinHeight: 40

    property int roundButtonBackgroundVerticalMargins: 10
    property int roundedButtonBackgroundVerticalMargins: 5

    property int userStatusEmojiSize: 8
    property int userStatusAnchorsMargin: 2
    property int accountServerAnchorsMargin: 10
    property int accountLabelsSpacing: 4
    property int accountsServerMargin: 6
    property int accountLabelsAnchorsMargin: 5
    property int accountLabelsLayoutMargin: 12
    property int accountLabelsLayoutTopMargin: 10

    // unified search constants
    readonly property int unifiedSearchDetailHeaderHeight: standardPrimaryButtonHeight
    readonly property int unifiedSearchFilterButtonMinimumWidth: 140
    readonly property real unifiedSearchFilterMenuWidthFactor: 1.5
    readonly property int unifiedSearchProviderMenuMaximumVisibleRows: 8
    readonly property int unifiedSearchPeoplePopupHorizontalMargin: standardPrimaryButtonHeight
    readonly property int unifiedSearchPeoplePopupHeight: 340
    readonly property int unifiedSearchPeoplePopupTopMargin: 150
    readonly property int unifiedSearchProviderHeaderHeight: 44
    readonly property int unifiedSearchPartialMatchesHeaderHeight: standardPrimaryButtonHeight
    readonly property int unifiedSearchPagingRowHeight: unifiedSearchProviderHeaderHeight
    readonly property int unifiedSearchLoadingPlaceholderCount: 3
    readonly property real unifiedSearchLoadingPlaceholderInitialWidthRatio: 0.72
    readonly property real unifiedSearchLoadingPlaceholderWidthStep: 0.07
    readonly property real unifiedSearchLoadingPlaceholderOpacity: 0.55
    readonly property real unifiedSearchPartialMatchOpacity: 0.72
    readonly property int unifiedSearchItemHeight: Math.max(44,
        unifiedSearchResultTitleFontSize * 2 + unifiedSearchResultTextSpacing + 8)
    readonly property int unifiedSearchResultTextLeftMargin: 18
    readonly property int unifiedSearchResultTextRightMargin: 16
    readonly property int unifiedSearchResultIconWidth: trayListItemIconSize * (1 - thumbnailImageSizeReduction)
    readonly property int unifiedSearchResultSmallIconWidth: trayListItemIconSize * (1 - thumbnailImageSizeReduction * 2)
    readonly property int unifiedSearchResultIconLeftMargin: 12
    readonly property int unifiedSearchResultTitleFontSize: pixelSize + extraSmallSpacing
    readonly property int unifiedSearchResultSublineFontSize: unifiedSearchResultTitleFontSize
    readonly property int unifiedSearchResultTextSpacing: extraSmallSpacing
    readonly property int unifiedSearchResultSectionItemLeftPadding: 16
    readonly property int unifiedSearchResultSectionItemVerticalPadding: 8
    readonly property int unifiedSearchResultNothingFoundHorizontalMargin: 10
    readonly property int unifiedSearchInputContainerHeight: 40
    readonly property int unifiedSearchInputIconSize: 24
    readonly property int unifiedSearchInputHorizontalPadding: 8
    readonly property int unifiedSearchInputControlInset: 4
    readonly property int unifiedSearchPlaceholderViewTitleFontPixelSize: pixelSize * 1.25
    readonly property int unifiedSearchPlaceholderViewSublineFontPixelSize: subLinePixelSize * 1.25

    readonly property int radioButtonCustomMarginLeftInner: 4
    readonly property int radioButtonCustomMarginLeftOuter: 5
    readonly property int radioButtonCustomRadius: 9
    readonly property int radioButtonIndicatorSize: 16

    readonly property var fontMetrics: FontMetrics {}

    readonly property int bigFontPixelSizeResolveConflictsDialog: wizardHeaderTitleFontPixelSize
    readonly property int fontPixelSizeResolveConflictsDialog: wizardBodyFontPixelSize
    readonly property int minimumWidthResolveConflictsDialog: 600
    readonly property int minimumHeightResolveConflictsDialog: 300
    
    readonly property int resolveConflictsLabelMargin: 28

    readonly property int defaultWidthGovernanceLabelsDialog: 400
    readonly property int defaultHeightGovernanceLabelsDialog: 300

    readonly property double trayFolderListButtonWidthScaleFactor: 1.75
    readonly property double trayFolderStatusIndicatorMouseHoverOpacityFactor: 0.2

    // animation durations
    readonly property int shortAnimationDuration: 200
    readonly property int veryLongAnimationDuration: 3000

    // sync status
    property int progressBarPreferredHeight: 9

    property int progressBarWidth: 100
    property int progressBarBackgroundHeight: 8
    property int progressBarContentHeight: 8
    property int progressBarRadius: 4
    property int progressBarContentBorderWidth: 1
    property int progressBarBackgroundBorderWidth: 1

    property int newActivitiesButtonWidth: 150
    property int newActivitiesButtonHeight: 40

    property real newActivitiesBgNormalOpacity: 0.8
    property real newActivitiesBgHoverOpacity: 1.0

    property int newActivityButtonDisappearTimeout: 5000
    property int newActivityButtonDisappearFadeTimeout: 250

    property int activityListScrollToTopTimerInterval: 50

    property int activityListScrollToTopVelocity: 10000

    readonly property real secondaryTextOpacity: 0.75
    readonly property real separatorOpacity: 0.1

    function secondaryTextColor(foreground, highlighted = false) {
        return highlighted ? foreground : Qt.alpha(foreground, secondaryTextOpacity)
    }

    function separatorColor(foreground: color): color {
        return Qt.alpha(foreground, separatorOpacity)
    }

    function variableSize(size) {
        return size * (1 + Math.min(pixelSize / 100, 1));
    }

    // some platforms (e.g. Windows 11) have a transparency set on palette colours, this function removes that
    function colorWithoutTransparency(color) {
        return Qt.rgba(color.r, color.g, color.b, 1)
    }
}
