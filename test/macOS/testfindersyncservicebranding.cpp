/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "config.h"

#undef APPLICATION_REV_DOMAIN
#define APPLICATION_REV_DOMAIN "org.example.brandedclient"

#include "../../src/gui/macOS/findersyncservice.mm"

#include "configfile.h"
#include "theme.h"

#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

using namespace Qt::StringLiterals;

class TestFinderSyncServiceBranding : public QObject
{
    Q_OBJECT

    enum class FailureMode {
        Disabled,
        SocketDestroyed,
        ServiceDestroyed,
    };

    QTemporaryDir configDirectory;

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(configDirectory.isValid());
        QVERIFY(OCC::ConfigFile::setConfDir(configDirectory.path()));
    }

    void errorsUseConfiguredApplicationDomain_data()
    {
        QTest::addColumn<FailureMode>("failureMode");
        QTest::addColumn<bool>("menuRequest");
        QTest::newRow("disabled status") << FailureMode::Disabled << false;
        QTest::newRow("disabled menu") << FailureMode::Disabled << true;
        QTest::newRow("stopped socket status") << FailureMode::SocketDestroyed << false;
        QTest::newRow("stopped socket menu") << FailureMode::SocketDestroyed << true;
        QTest::newRow("destroyed service status") << FailureMode::ServiceDestroyed << false;
        QTest::newRow("destroyed service menu") << FailureMode::ServiceDestroyed << true;
    }

    void errorsUseConfiguredApplicationDomain()
    {
        QFETCH(FailureMode, failureMode);
        QFETCH(bool, menuRequest);
        auto service = std::make_unique<OCC::Mac::FinderSyncService>();
        auto socketApi = std::make_unique<OCC::SocketApi>();
        if (failureMode != FailureMode::Disabled) {
            service->setSocketApi(socketApi.get());
        }
        const auto delegate = (__bridge id<FinderSyncAppProtocol>)service->delegate();
        __block auto callbackCount = 0;
        void (^reply)(id, NSError *) = ^(id result, NSError *error) {
            ++callbackCount;
            QVERIFY(result == nil);
            QVERIFY(error != nil);
            QCOMPARE(error.code, 1);
            QCOMPARE(QString::fromNSString(error.domain), u"org.example.brandedclient.FinderSyncService"_s);
        };
        if (menuRequest) {
            [delegate getMenuItemsForPaths:@[ @"/outside-sync-root" ]
                         completionHandler:^(NSArray<NSDictionary *> *items, NSError *error) { reply(items, error); }];
        } else {
            [delegate retrieveFileStatusForPath:@"/outside-sync-root" completionHandler:^(NSString *status, NSError *error) { reply(status, error); }];
        }
        QCOMPARE(callbackCount, 0);
        if (failureMode == FailureMode::ServiceDestroyed) {
            service.reset();
        } else if (failureMode == FailureMode::SocketDestroyed) {
            socketApi.reset();
            service->setSocketApi(nullptr);
        }
        QTRY_COMPARE(callbackCount, 1);
        QCoreApplication::processEvents();
        QCOMPARE(callbackCount, 1);
    }

    void localizedStringsIncludeMenuTitleWhenIntegrationIsDisabled()
    {
        OCC::Mac::FinderSyncService service;
        QVERIFY(!service.socketApi());
        const auto delegate = (__bridge id<FinderSyncAppProtocol>)service.delegate();
        __block auto completed = false;
        [delegate getLocalizedStringsWithCompletionHandler:^(NSDictionary<NSString *, NSString *> *strings, NSError *error) {
            QVERIFY(error == nil);
            QCOMPARE(QString::fromNSString(strings[@"CONTEXT_MENU_TITLE"]), OCC::Theme::instance()->appNameGUI());
            completed = true;
        }];
        QTRY_VERIFY(completed);
    }
};

QTEST_GUILESS_MAIN(TestFinderSyncServiceBranding)
#include "testfindersyncservicebranding.moc"
