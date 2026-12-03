/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "guiutility.h"
#include "macOS/nativealert_mac.h"

#include <QCheckBox>
#include <QGuiApplication>
#include <QMessageBox>
#include <QPushButton>
#include <QSignalSpy>
#include <QTest>

#import <AppKit/AppKit.h>

using namespace OCC;

namespace
{

NSWindow *nativeWindow(QWidget *widget)
{
    return ((__bridge NSView *)reinterpret_cast<void *>(widget->winId())).window;
}

void collectViews(NSView *view, Class viewClass, NSMutableArray *views)
{
    if ([view isKindOfClass:viewClass]) {
        [views addObject:view];
    }
    for (NSView *subview in view.subviews) {
        collectViews(subview, viewClass, views);
    }
}

NSButton *sheetButton(NSWindow *sheet, const QString &title)
{
    NSMutableArray *buttons = [NSMutableArray array];
    collectViews(sheet.contentView, [NSButton class], buttons);
    for (NSButton *button in buttons) {
        if (QString::fromNSString(button.title) == title) {
            return button;
        }
    }
    return nil;
}

QStringList sheetTexts(NSWindow *sheet)
{
    NSMutableArray *fields = [NSMutableArray array];
    collectViews(sheet.contentView, [NSTextField class], fields);
    QStringList texts;
    for (NSTextField *field in fields) {
        texts.append(QString::fromNSString(field.stringValue));
    }
    return texts;
}

}

class TestMacNativeAlert : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void init()
    {
        if (QGuiApplication::platformName() != QLatin1String("cocoa")) {
            QSKIP("Native alert sheets need the Cocoa platform");
        }
        _window = std::make_unique<QWidget>();
        _window->resize(600, 400);
        _window->show();
        QVERIFY(QTest::qWaitForWindowExposed(_window.get()));
    }

    void cleanup()
    {
        _window.reset();
    }

    void testSheetPassesClickToMessageBox()
    {
        const auto messageBox = new QMessageBox(QMessageBox::Question,
                                                QStringLiteral("Confirm Folder Sync Connection Removal"),
                                                QStringLiteral("<p>Do you really want to stop syncing the folder <i>Documents</i>?</p>"
                                                               "<p><b>Note:</b> This will <b>not</b> delete any files.</p>"),
                                                QMessageBox::NoButton,
                                                _window.get());
        messageBox->setAttribute(Qt::WA_DeleteOnClose);
        const auto removeButton = Utility::addDestructiveButton(messageBox, QStringLiteral("Remove Folder Sync Connection"), QMessageBox::YesRole);
        messageBox->addButton(QStringLiteral("Cancel"), QMessageBox::NoRole);
        messageBox->setCheckBox(new QCheckBox(QStringLiteral("Do not ask again")));
        QAbstractButton *clickedButton = nullptr;
        auto checkBoxChecked = false;
        connect(messageBox, &QMessageBox::finished, this, [messageBox, &clickedButton, &checkBoxChecked] {
            clickedButton = messageBox->clickedButton();
            checkBoxChecked = messageBox->checkBox()->isChecked();
        });
        QSignalSpy destroyedSpy(messageBox, &QObject::destroyed);

        Utility::openMessageBox(messageBox);

        NSWindow *sheet = nativeWindow(_window.get()).attachedSheet;
        QVERIFY(sheet);
        QVERIFY(!messageBox->isVisible());
        const auto texts = sheetTexts(sheet);
        QVERIFY(texts.contains(QStringLiteral("Do you really want to stop syncing the folder Documents?")));
        QVERIFY(texts.contains(QStringLiteral("Note: This will not delete any files.")));

        NSButton *alertRemoveButton = sheetButton(sheet, QStringLiteral("Remove Folder Sync Connection"));
        NSButton *alertCancelButton = sheetButton(sheet, QStringLiteral("Cancel"));
        NSButton *suppressionButton = sheetButton(sheet, QStringLiteral("Do not ask again"));
        QVERIFY(alertRemoveButton);
        QVERIFY(alertCancelButton);
        QVERIFY(suppressionButton);
        QVERIFY(alertRemoveButton.hasDestructiveAction);
        QVERIFY(!alertCancelButton.hasDestructiveAction);
        // AppKit clears the Return key equivalent while the application is inactive, the default button cell stays.
        QVERIFY(sheet.defaultButtonCell == alertCancelButton.cell);
        QVERIFY(QString::fromNSString(alertRemoveButton.keyEquivalent).isEmpty());

        [suppressionButton performClick:nil];
        [alertRemoveButton performClick:nil];

        QTRY_COMPARE(clickedButton, removeButton);
        QVERIFY(checkBoxChecked);
        QVERIFY(destroyedSpy.wait());
        QTRY_VERIFY(!nativeWindow(_window.get()).attachedSheet);
    }

    void testEscapeAndDefaultButtons()
    {
        QMessageBox messageBox(QMessageBox::Question,
                               QStringLiteral("Sync Running"),
                               QStringLiteral("The syncing operation is running.<br/>Do you want to terminate it?"),
                               QMessageBox::Yes | QMessageBox::No,
                               _window.get());
        QSignalSpy acceptedSpy(&messageBox, &QDialog::accepted);

        Utility::openMessageBox(&messageBox);

        NSWindow *sheet = nativeWindow(_window.get()).attachedSheet;
        QVERIFY(sheet);
        NSButton *yesButton = sheetButton(sheet, messageBox.button(QMessageBox::Yes)->text().remove(QLatin1Char('&')));
        NSButton *noButton = sheetButton(sheet, messageBox.button(QMessageBox::No)->text().remove(QLatin1Char('&')));
        QVERIFY(yesButton);
        QVERIFY(noButton);
        QVERIFY(sheet.defaultButtonCell == yesButton.cell);
        QCOMPARE(QString::fromNSString(noButton.keyEquivalent), QStringLiteral("\e"));

        [yesButton performClick:nil];

        QTRY_COMPARE(acceptedSpy.count(), 1);
        QCOMPARE(messageBox.clickedButton(), messageBox.button(QMessageBox::Yes));
    }

    void testDeletingMessageBoxEndsSheet()
    {
        auto messageBox = new QMessageBox(QMessageBox::Warning, QString(), QStringLiteral("Remove all files?"), QMessageBox::Ok, _window.get());
        QAbstractButton *clickedButton = nullptr;
        connect(messageBox, &QMessageBox::buttonClicked, this, [&clickedButton](QAbstractButton *button) {
            clickedButton = button;
        });

        Utility::openMessageBox(messageBox);
        QVERIFY(nativeWindow(_window.get()).attachedSheet);

        delete messageBox;

        QTRY_VERIFY(!nativeWindow(_window.get()).attachedSheet);
        QVERIFY(!clickedButton);
    }

    void testFallsBackWithoutNativeAlert()
    {
        QMessageBox withDetails(QMessageBox::Warning, QString(), QStringLiteral("Moving file failed"), QMessageBox::Ok, _window.get());
        withDetails.setDetailedText(QStringLiteral("report.pdf is locked"));
        QVERIFY(!Mac::NativeAlert::openSheet(&withDetails));

        QWidget hiddenWindow;
        QMessageBox withHiddenParent(QMessageBox::Warning, QString(), QStringLiteral("Moving file failed"), QMessageBox::Ok, &hiddenWindow);
        QVERIFY(!Mac::NativeAlert::openSheet(&withHiddenParent));

        QVERIFY(!nativeWindow(_window.get()).attachedSheet);
    }

private:
    std::unique_ptr<QWidget> _window;
};

QTEST_MAIN(TestMacNativeAlert)
#include "testmacnativealert.moc"
