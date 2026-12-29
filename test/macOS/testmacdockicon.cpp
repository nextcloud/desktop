/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "foregroundbackground_interface.h"

#include <QApplication>
#include <QDialog>
#include <QMessageBox>
#include <QWindow>
#include <QtTest>

#import <AppKit/NSApplication.h>

using namespace Qt::StringLiterals;

static_assert(__has_feature(objc_arc), "MacDockIcon tests require ARC.");

class TestMacDockIcon : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        if (NSApp.activationPolicy != NSApplicationActivationPolicyAccessory) {
            QVERIFY([NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]);
        }
        qApp->installEventFilter(new ForegroundBackground(qApp));
    }

    void testDockIconStaysUntilLastWindowCloses_data()
    {
        QTest::addColumn<bool>("closeSettingsFirst");
        QTest::newRow("activities first") << false;
        QTest::newRow("settings first") << true;
    }

    void testDockIconStaysUntilLastWindowCloses()
    {
        QFETCH(bool, closeSettingsFirst);
        QWidget settings;
        QWindow activities;
        settings.show();
        activities.show();
        QTRY_COMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyRegular);

        QVERIFY(closeSettingsFirst ? settings.close() : activities.close());
        QCOMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyRegular);

        QVERIFY(closeSettingsFirst ? activities.close() : settings.close());
        QTRY_COMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyAccessory);
    }

    void testDialogVisibility()
    {
        QDialog dialog;
        dialog.open();
        QTRY_COMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyRegular);

        dialog.hide();
        QTRY_COMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyAccessory);
    }

    void testNativeMessageBox()
    {
        QMessageBox question{QMessageBox::Question, u"Question"_s, u"Continue?"_s, QMessageBox::Yes | QMessageBox::No};
        question.setWindowModality(Qt::ApplicationModal);
        question.show();
        QVERIFY(question.testAttribute(Qt::WA_DontShowOnScreen));
        // Processing events here would enter the native alert's modal loop.
        QCOMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyRegular);

        question.reject();
        QTRY_COMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyAccessory);
    }

    void testTrayWindowsStayInBackground()
    {
        QWidget popup{nullptr, Qt::Popup};
        popup.show();
        QCOMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyAccessory);

        QWindow notification;
        notification.setFlags(Qt::Dialog | Qt::FramelessWindowHint);
        notification.show();
        QCOMPARE(NSApp.activationPolicy, NSApplicationActivationPolicyAccessory);
    }
};

QTEST_MAIN(TestMacDockIcon)
#include "testmacdockicon.moc"
