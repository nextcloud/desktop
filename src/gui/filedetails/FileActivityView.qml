/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts
import QtQuick.Controls

import com.nextcloud.desktopclient
import Style
import "../tray"
import "../activity/qml"

ActivityList {
    id: root

    property alias providerFileId: activityListModel.providerFileId
    property alias localPath: activityListModel.localPath
    property alias accountState: activityListModel.accountState

    isFileActivityList: true
    model: FileActivityListModel {
        id: activityListModel
    }
}
