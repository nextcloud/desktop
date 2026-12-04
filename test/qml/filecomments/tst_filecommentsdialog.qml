/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtTest

import "../../../src/gui/filecomments"

Item {
    id: testRoot

    width: 200
    height: 100

    Component {
        id: dialogComponent

        FileCommentsDialog {
            account: null
            fileId: "42"
            fileName: "report.odt"
        }
    }

    TestCase {
        id: testCase

        name: "FileCommentsDialog"
        when: windowShown

        property FileCommentsDialog dialog
        property var model
        property var commentField
        property var sendButton
        property var commentsList

        function init()
        {
            dialog = createTemporaryObject(dialogComponent, testRoot);
            verify(dialog);
            model = findChild(dialog, "commentsModel");
            commentField = findChild(dialog, "commentField");
            sendButton = findChild(dialog, "sendButton");
            commentsList = findChild(dialog, "commentsList");
            verify(model);
            verify(commentField);
            verify(sendButton);
            verify(commentsList);
            tryCompare(dialog, "visible", true);
        }

        function addComments()
        {
            model.append({ author: "Alice Example", message: "Please check this, @Bob Builder", timeAgo: "5 minutes ago", isUnread: true, mentionsCurrentUser: true });
            model.append({ author: "Carol", message: "Looks fine", timeAgo: "1 day ago", isUnread: false, mentionsCurrentUser: false });
            model.unreadCount = 1;
            tryCompare(commentsList, "count", 2);
        }

        function test_loadsCommentsOfTheFile()
        {
            compare(model.fileId, "42");
            compare(model.refreshCount, 1);
            verify(dialog.title.indexOf("report.odt") !== -1);
        }

        function test_showsCommentsWithUnreadAndMentionState()
        {
            addComments();
            verify(findChild(dialog, "unreadSummary").visible);
            tryCompare(findChild(dialog, "noCommentsLabel"), "visible", false);

            commentsList.forceLayout();
            const unread = commentsList.itemAtIndex(0);
            const read = commentsList.itemAtIndex(1);
            verify(unread);
            verify(read);
            compare(unread.author, "Alice Example");
            verify(findChild(unread, "unreadLabel").visible);
            verify(findChild(unread, "mentionLabel").visible);
            verify(!findChild(read, "unreadLabel").visible);
            verify(!findChild(read, "mentionLabel").visible);
            verify(unread.Accessible.name.indexOf("Alice Example") !== -1);
        }

        function test_commentFieldUsesCommentTextSize()
        {
            addComments();
            commentsList.forceLayout();
            const messageLabel = findChild(commentsList.itemAtIndex(0), "messageLabel");
            verify(messageLabel);
            commentField.text = "Thanks!";
            compare(commentField.font.pointSize, messageLabel.font.pointSize);
            compare(commentField.font.pixelSize, messageLabel.font.pixelSize);
        }

        function test_emptyAndErrorStates()
        {
            const noCommentsLabel = findChild(dialog, "noCommentsLabel");
            const errorLabel = findChild(dialog, "errorLabel");
            verify(noCommentsLabel.visible);
            verify(!errorLabel.visible);
            verify(!findChild(dialog, "unreadSummary").visible);
            verify(!findChild(dialog, "olderCommentsHint").visible);

            model.errorMessage = "Could not load the comments: server error";
            verify(errorLabel.visible);
            compare(errorLabel.text, model.errorMessage);
            verify(!noCommentsLabel.visible);

            model.errorMessage = "";
            model.busy = true;
            verify(!noCommentsLabel.visible);

            model.hasOlderComments = true;
            verify(findChild(dialog, "olderCommentsHint").visible);
        }

        function test_sendsInputOnlyWhenIdle()
        {
            verify(!sendButton.enabled);
            commentField.text = "   ";
            verify(!sendButton.enabled);

            commentField.text = "Thanks!";
            verify(sendButton.enabled);
            model.busy = true;
            verify(!sendButton.enabled);
            model.busy = false;

            mouseClick(sendButton);
            compare(model.postedMessages, ["Thanks!"]);
            compare(commentField.text, "Thanks!");

            model.commentPosted();
            compare(commentField.text, "");
        }

        function test_sendShortcut()
        {
            const shortcut = findChild(dialog, "sendShortcut");
            verify(shortcut);
            verify(shortcut.sequences.indexOf("Ctrl+Return") !== -1);

            shortcut.activated();
            compare(model.postedMessages, []);

            commentField.text = "Line one";
            shortcut.activated();
            compare(model.postedMessages, ["Line one"]);
        }
    }
}
