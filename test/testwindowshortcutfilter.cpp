/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "windowshortcutfilter.h"

#include <QApplication>
#include <QDialog>
#include <QKeySequence>
#include <QLineEdit>
#include <QSignalSpy>
#include <QTest>
#include <QVBoxLayout>
#include <QWindow>

using namespace OCC;

namespace
{

QKeyCombination firstBinding(const QKeySequence::StandardKey key)
{
    const auto bindings = QKeySequence::keyBindings(key);
    return bindings.isEmpty() ? QKeyCombination() : bindings.constFirst()[0];
}

void pressKeyCombination(QWidget *widget, const QKeyCombination combination)
{
    QTest::keyClick(widget, combination.key(), combination.keyboardModifiers());
}

void pressKeyCombination(QWindow *window, const QKeyCombination combination)
{
    QTest::keyClick(window, combination.key(), combination.keyboardModifiers());
}

}

class TestWindowShortcutFilter : public QObject
{
    Q_OBJECT

    WindowShortcutFilter *_filter = nullptr;

private Q_SLOTS:
    void init()
    {
        _filter = new WindowShortcutFilter(this);
        qApp->installEventFilter(_filter);
    }

    void cleanup()
    {
        qApp->removeEventFilter(_filter);
        delete _filter;
        _filter = nullptr;
    }

    void closeShortcutRejectsTheDialogOfTheFocusWidget()
    {
        const auto closeKey = firstBinding(QKeySequence::Close);
        QVERIFY(closeKey.key() != Qt::Key_unknown);

        QDialog dialog;
        auto *const lineEdit = new QLineEdit(&dialog);
        (new QVBoxLayout(&dialog))->addWidget(lineEdit);
        QSignalSpy rejectedSpy(&dialog, &QDialog::rejected);
        dialog.show();
        QVERIFY(QTest::qWaitForWindowExposed(&dialog));

        pressKeyCombination(lineEdit, closeKey);

        QVERIFY(!dialog.isVisible());
        QCOMPARE(rejectedSpy.count(), 1);
        QCOMPARE(dialog.result(), int(QDialog::Rejected));
    }

    void closeShortcutReachingTheWindowHandleClosesTheDialog()
    {
        const auto closeKey = firstBinding(QKeySequence::Close);
        QVERIFY(closeKey.key() != Qt::Key_unknown);

        QDialog dialog;
        dialog.show();
        dialog.activateWindow();
        QVERIFY(QTest::qWaitForWindowActive(&dialog));
        QVERIFY(dialog.windowHandle());

        pressKeyCombination(dialog.windowHandle(), closeKey);

        QVERIFY(!dialog.isVisible());
    }

    void closeShortcutLeavesPopupsToTheirOwner()
    {
        const auto closeKey = firstBinding(QKeySequence::Close);
        QVERIFY(closeKey.key() != Qt::Key_unknown);

        QWidget popup(nullptr, Qt::Popup);
        popup.resize(100, 100);
        popup.show();
        QVERIFY(QTest::qWaitForWindowExposed(&popup));

        pressKeyCombination(&popup, closeKey);

        QVERIFY(popup.isVisible());
    }

    void closeShortcutLeavesNonWidgetWindowsToTheirOwnShortcut()
    {
        const auto closeKey = firstBinding(QKeySequence::Close);
        QVERIFY(closeKey.key() != Qt::Key_unknown);

        QWindow window;
        window.resize(100, 100);
        window.show();
        window.requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(&window));

        pressKeyCombination(&window, closeKey);

        QVERIFY(window.isVisible());
    }

    void otherKeysReachTheFocusWidget()
    {
        QDialog dialog;
        auto *const lineEdit = new QLineEdit(&dialog);
        (new QVBoxLayout(&dialog))->addWidget(lineEdit);
        QSignalSpy settingsSpy(_filter, &WindowShortcutFilter::settingsRequested);
        dialog.show();
        QVERIFY(QTest::qWaitForWindowExposed(&dialog));

        QTest::keyClick(lineEdit, Qt::Key_W);

        QVERIFY(dialog.isVisible());
        QCOMPARE(lineEdit->text(), QStringLiteral("w"));
        QCOMPARE(settingsSpy.count(), 0);
    }

    void preferencesShortcutRequestsSettingsFromAnyWindow()
    {
        const auto preferencesKey = firstBinding(QKeySequence::Preferences);
        if (preferencesKey.key() == Qt::Key_unknown) {
            QSKIP("This platform has no standard Preferences shortcut");
        }

        QSignalSpy settingsSpy(_filter, &WindowShortcutFilter::settingsRequested);

        QDialog dialog;
        auto *const lineEdit = new QLineEdit(&dialog);
        (new QVBoxLayout(&dialog))->addWidget(lineEdit);
        dialog.show();
        QVERIFY(QTest::qWaitForWindowExposed(&dialog));
        pressKeyCombination(lineEdit, preferencesKey);
        QCOMPARE(settingsSpy.count(), 1);
        QVERIFY(lineEdit->text().isEmpty());
        QVERIFY(dialog.isVisible());

        QWindow window;
        window.resize(100, 100);
        window.show();
        QVERIFY(QTest::qWaitForWindowExposed(&window));
        pressKeyCombination(&window, preferencesKey);
        QCOMPARE(settingsSpy.count(), 2);
        QVERIFY(window.isVisible());
    }
};

QTEST_MAIN(TestWindowShortcutFilter)
#include "testwindowshortcutfilter.moc"
