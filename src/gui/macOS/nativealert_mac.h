/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

class QMessageBox;

namespace OCC::Mac::NativeAlert
{

/**
 * Rewrites the text of @p messageBox into the form of a native alert.
 *
 * Rich text becomes plain text, since native alerts cannot show markup. The first line
 * becomes the alert message and the remaining lines go in front of the informative text.
 */
void usePlainAlertText(QMessageBox *messageBox);

/**
 * Shows @p messageBox as a native alert sheet on the window of its parent widget.
 *
 * Returns at once; the clicked button is passed on to @p messageBox, which then emits its
 * usual signals as if it had been shown itself. Returns false and shows nothing when there
 * is no visible native parent window or the message box has detailed text, which a native
 * alert cannot show.
 */
bool openSheet(QMessageBox *messageBox);

} // namespace OCC::Mac::NativeAlert
