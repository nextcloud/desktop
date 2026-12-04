/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "nativealert_mac.h"

#include <QCheckBox>
#include <QGuiApplication>
#include <QMessageBox>
#include <QPointer>
#include <QPushButton>
#include <QTextDocument>
#include <QWindow>

#include <algorithm>

#import <AppKit/AppKit.h>

static_assert(__has_feature(objc_arc), "nativealert_mac requires ARC.");

namespace {

// Right-to-left position of each role in a macOS alert, as in QDialogButtonBox::MacLayout.
int alertPosition(QMessageBox::ButtonRole role)
{
    switch (role) {
    case QMessageBox::YesRole:
        return 0;
    case QMessageBox::NoRole:
        return 1;
    case QMessageBox::AcceptRole:
        return 2;
    case QMessageBox::RejectRole:
        return 3;
    case QMessageBox::DestructiveRole:
        return 4;
    default:
        return 5;
    }
}

QString withoutMnemonic(const QString &text)
{
    QString result;
    result.reserve(text.size());
    for (auto i = 0; i < text.size(); ++i) {
        if (text.at(i) == QLatin1Char('&') && i + 1 < text.size()) {
            ++i;
        }
        result.append(text.at(i));
    }
    return result;
}

NSAlertStyle alertStyle(QMessageBox::Icon icon)
{
    switch (icon) {
    case QMessageBox::Warning:
        return NSAlertStyleWarning;
    case QMessageBox::Critical:
        return NSAlertStyleCritical;
    default:
        return NSAlertStyleInformational;
    }
}

QAbstractButton *implicitDefaultButton(const QMessageBox *messageBox, const QList<QAbstractButton *> &buttons)
{
    const auto it = std::find_if(buttons.cbegin(), buttons.cend(), [messageBox](QAbstractButton *button) {
        const auto role = messageBox->buttonRole(button);
        return role == QMessageBox::AcceptRole || role == QMessageBox::YesRole;
    });
    return it != buttons.cend() ? *it : buttons.value(0);
}

QAbstractButton *implicitEscapeButton(const QMessageBox *messageBox, const QList<QAbstractButton *> &buttons)
{
    if (buttons.size() == 1) {
        return buttons.first();
    }
    for (const auto role : {QMessageBox::RejectRole, QMessageBox::NoRole}) {
        const auto it = std::find_if(buttons.cbegin(), buttons.cend(), [messageBox, role](QAbstractButton *button) {
            return messageBox->buttonRole(button) == role;
        });
        if (it != buttons.cend()) {
            return *it;
        }
    }
    return nullptr;
}

NSAlert *createAlert(QMessageBox *messageBox, const QList<QAbstractButton *> &buttons)
{
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = messageBox->text().toNSString();
    alert.informativeText = messageBox->informativeText().toNSString();
    alert.alertStyle = alertStyle(messageBox->icon());

    const auto defaultButton = messageBox->defaultButton() ? messageBox->defaultButton() : implicitDefaultButton(messageBox, buttons);
    const auto escapeButton = messageBox->escapeButton() ? messageBox->escapeButton() : implicitEscapeButton(messageBox, buttons);

    for (auto index = 0; index < buttons.size(); ++index) {
        const auto button = buttons.at(index);
        NSButton *alertButton = [alert addButtonWithTitle:withoutMnemonic(button->text()).toNSString()];
        alertButton.tag = NSAlertFirstButtonReturn + index;
        alertButton.hasDestructiveAction = messageBox->buttonRole(button) == QMessageBox::DestructiveRole;
        if (button == defaultButton) {
            alertButton.keyEquivalent = @"\r";
        } else if (button == escapeButton) {
            alertButton.keyEquivalent = @"\e";
        } else {
            alertButton.keyEquivalent = @"";
        }
    }

    if (const auto checkBox = messageBox->checkBox()) {
        alert.showsSuppressionButton = YES;
        alert.suppressionButton.title = withoutMnemonic(checkBox->text()).toNSString();
        alert.suppressionButton.state = checkBox->isChecked() ? NSControlStateValueOn : NSControlStateValueOff;
    }

    return alert;
}

} // namespace

namespace OCC::Mac::NativeAlert
{

void usePlainAlertText(QMessageBox *messageBox)
{
    auto text = messageBox->text();
    if (messageBox->textFormat() == Qt::RichText || (messageBox->textFormat() == Qt::AutoText && Qt::mightBeRichText(text))) {
        QTextDocument document;
        document.setHtml(text);
        text = document.toPlainText();
    }

    const auto lineEnd = text.indexOf(QLatin1Char('\n'));
    if (lineEnd >= 0) {
        auto informativeText = text.mid(lineEnd + 1).trimmed();
        if (!messageBox->informativeText().isEmpty()) {
            informativeText += QStringLiteral("\n\n") + messageBox->informativeText();
        }
        messageBox->setInformativeText(informativeText);
        text.truncate(lineEnd);
    }

    messageBox->setTextFormat(Qt::PlainText);
    messageBox->setText(text.trimmed());
}

bool openSheet(QMessageBox *messageBox)
{
    if (QGuiApplication::platformName() != QLatin1String("cocoa") || !messageBox->detailedText().isEmpty()
        || !messageBox->parentWidget()) {
        return false;
    }

    const auto parentWindow = messageBox->parentWidget()->window()->windowHandle();
    if (!parentWindow || !parentWindow->isVisible()) {
        return false;
    }
    NSWindow *sheetParent = ((__bridge NSView *)reinterpret_cast<void *>(parentWindow->winId())).window;
    if (!sheetParent) {
        return false;
    }

    auto buttons = messageBox->buttons();
    std::stable_sort(buttons.begin(), buttons.end(), [messageBox](QAbstractButton *left, QAbstractButton *right) {
        return alertPosition(messageBox->buttonRole(left)) < alertPosition(messageBox->buttonRole(right));
    });
    NSAlert *alert = createAlert(messageBox, buttons);

    // The message box has no window of its own, so its destruction has to take the sheet down.
    const auto destroyedConnection = QObject::connect(messageBox, &QObject::destroyed, [sheetParent, alert] {
        [sheetParent endSheet:alert.window returnCode:NSModalResponseAbort];
    });

    QPointer<QMessageBox> guardedMessageBox(messageBox);
    QList<QPointer<QAbstractButton>> guardedButtons(buttons.cbegin(), buttons.cend());
    [alert beginSheetModalForWindow:sheetParent completionHandler:^(NSModalResponse response) {
        QObject::disconnect(destroyedConnection);
        const auto index = response - NSAlertFirstButtonReturn;
        if (!guardedMessageBox || index < 0 || index >= guardedButtons.size() || !guardedButtons.at(index)) {
            return;
        }
        if (const auto checkBox = guardedMessageBox->checkBox()) {
            checkBox->setChecked(alert.suppressionButton.state == NSControlStateValueOn);
        }
        guardedButtons.at(index)->click();
    }];
    return true;
}

} // namespace OCC::Mac::NativeAlert
