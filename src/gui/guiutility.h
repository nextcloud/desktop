/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2017 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef GUIUTILITY_H
#define GUIUTILITY_H

#include <QMessageBox>
#include <QString>
#include <QUrl>
#include <QWidget>

#include <functional>

#include "common/pinstate.h"

class QLabel;
class QPushButton;

namespace OCC {
namespace Utility {

    /** Open an url in the browser.
     *
     * If launching the browser fails, display a message.
     */
    bool openBrowser(const QUrl &url, QWidget *errorWidgetParent = nullptr);

    /** Start composing a new email message.
     *
     * If launching the email program fails, display a message.
     */
    bool openEmailComposer(const QString &subject, const QString &body,
        QWidget *errorWidgetParent);

    /** Returns a translated string indicating the current availability.
     *
     * This will be used in context menus to describe the current state.
     */
    QString vfsCurrentAvailabilityText(VfsItemAvailability availability);

    /** Translated text for "making items always available locally" */
    QString vfsPinActionText();

    /** Translated text for "free up local space" (and unpinning the item) */
    QString vfsFreeSpaceActionText();

    /** Ask before enabling an experimental virtual files mode. */
    void askExperimentalVirtualFilesFeature(QWidget *receiver, const std::function<void(bool enable)> &callback);

    /** Apply the standard inline error label styling used by setup dialogs. */
    void initErrorLabel(QLabel *errorLabel);

    /** Dim a hint label while preserving its current palette. */
    void customizeHintLabel(QLabel *label);

    /** Add a button that confirms a destructive action, such as removing a connection.
     *
     * On macOS the button gets QMessageBox::DestructiveRole, which native alerts show in red.
     * Other platforms use @p role, so that their button order stays the same.
     */
    QPushButton *addDestructiveButton(QMessageBox *messageBox, const QString &text, QMessageBox::ButtonRole role);

    /** Show a message box and return at once, like QDialog::open().
     *
     * On macOS the text takes the form of a native alert, and with a visible parent window the
     * message box is shown as a native alert sheet of that window. Without one, Qt shows the
     * message box itself: Qt would start a native application-modal alert from a timer, which
     * keeps all other Qt timers from firing until the alert is closed.
     */
    void openMessageBox(QMessageBox *messageBox);

    /** Show a message box and return once it is closed, like QDialog::exec().
     *
     * On macOS the text takes the form of a native alert, so that Qt can show it as one. It is
     * not shown as a sheet: Qt does not run native alert sheets from a nested event loop.
     */
    void execMessageBox(QMessageBox *messageBox);

} // namespace Utility
} // namespace OCC

#endif
