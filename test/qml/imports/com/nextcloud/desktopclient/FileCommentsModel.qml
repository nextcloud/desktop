/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQml.Models

// Test replacement for the production C++ type; records the calls made by the dialog.
ListModel {
    property var account: null
    property string fileId: ""
    property bool busy: false
    property string errorMessage: ""
    property int unreadCount: 0
    property bool hasOlderComments: false

    property int refreshCount: 0
    property var postedMessages: []

    signal commentPosted()

    function refresh() {
        ++refreshCount
    }

    function postComment(message) {
        postedMessages = postedMessages.concat([message])
    }
}
