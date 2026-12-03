/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QtTest>

#include <QDir>
#include <QFileInfo>
#include <QSignalSpy>

#include "macOS/findersyncbrokeridentity.h"
#include "macOS/syncstatuswidgetcenter.h"
#include "macOS/syncstatuswidgetcommandobserver.h"

#include <notify.h>

using namespace OCC::Mac;

/**
 * Pins what the client shares with the widget extension: the snapshot location and the command
 * notifications. SyncStatusWidgetKit's tests pin the extension's side of the same strings.
 */
class TestSyncStatusWidgetBridge : public QObject
{
    Q_OBJECT

    static constexpr auto deliveryTimeout = 5000;

    static void post(SyncStatusWidgetCommandObserver::Command command)
    {
        QCOMPARE(notify_post(SyncStatusWidgetCommandObserver::notificationName(command).toUtf8().constData()), NOTIFY_STATUS_OK);
    }

private Q_SLOTS:
    void snapshotLivesInTheAppGroupContainer()
    {
        const QFileInfo snapshot(SyncStatusWidgetCenter::snapshotPath());
        QCOMPARE(snapshot.fileName(), QStringLiteral("SyncStatusWidget.json"));
        QCOMPARE(snapshot.dir().dirName(), FinderSyncBrokerIdentity::appGroupIdentifier());
    }

    void notificationNamesArePrefixedWithTheAppGroup()
    {
        const auto prefix = FinderSyncBrokerIdentity::appGroupIdentifier();
        QCOMPARE(SyncStatusWidgetCommandObserver::notificationName(SyncStatusWidgetCommandObserver::Command::Pause),
                 prefix + QStringLiteral(".syncstatuswidget.pause"));
        QCOMPARE(SyncStatusWidgetCommandObserver::notificationName(SyncStatusWidgetCommandObserver::Command::Resume),
                 prefix + QStringLiteral(".syncstatuswidget.resume"));
    }

    void postedCommandsAreReceived()
    {
        SyncStatusWidgetCommandObserver observer;
        QSignalSpy commands(&observer, &SyncStatusWidgetCommandObserver::commandReceived);

        post(SyncStatusWidgetCommandObserver::Command::Pause);
        QVERIFY(commands.wait(deliveryTimeout));
        QCOMPARE(commands.size(), 1);
        QCOMPARE(commands.takeFirst().first().value<SyncStatusWidgetCommandObserver::Command>(), SyncStatusWidgetCommandObserver::Command::Pause);

        post(SyncStatusWidgetCommandObserver::Command::Resume);
        QVERIFY(commands.wait(deliveryTimeout));
        QCOMPARE(commands.size(), 1);
        QCOMPARE(commands.takeFirst().first().value<SyncStatusWidgetCommandObserver::Command>(), SyncStatusWidgetCommandObserver::Command::Resume);
    }

    void destroyedObserversReceiveNothing()
    {
        auto observer = std::make_unique<SyncStatusWidgetCommandObserver>();
        QSignalSpy commands(observer.get(), &SyncStatusWidgetCommandObserver::commandReceived);
        observer.reset();

        // A registration outliving its observer would deliver to a deleted object.
        post(SyncStatusWidgetCommandObserver::Command::Pause);
        QTest::qWait(deliveryTimeout / 10);
        QCOMPARE(commands.size(), 0);
    }
};

QTEST_GUILESS_MAIN(TestSyncStatusWidgetBridge)
#include "testsyncstatuswidgetbridge.moc"
