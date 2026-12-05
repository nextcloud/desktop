/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "networkinformation.h"

#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestNetworkInformation : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    // Runs first: Qt keeps a loaded backend until the application object is destroyed.
    void loadBackendLoadsOnce()
    {
        QCOMPARE(QNetworkInformation::instance(), nullptr);

        const auto networkInformation = NetworkInformation::loadBackend();
        QVERIFY(networkInformation);
        QCOMPARE(networkInformation, QNetworkInformation::instance());
        QVERIFY(!networkInformation->backendName().isEmpty());

        const auto availableBackends = QNetworkInformation::availableBackends();
        if (availableBackends.isEmpty()) {
            QCOMPARE(networkInformation->backendName(), u"dummy"_s);
            QVERIFY(!networkInformation->supports(QNetworkInformation::Feature::Reachability));
        }

#ifdef Q_OS_MACOS
        const auto appleBackendName = u"applenetworkinformation"_s;
        if (availableBackends.contains(appleBackendName)) {
            QCOMPARE(networkInformation->backendName(), appleBackendName);
            QVERIFY(networkInformation->supports(QNetworkInformation::Feature::Reachability));
        }
#endif

        // Other users asking for different features get the backend that is already loaded.
        QNetworkInformation::loadBackendByFeatures(QNetworkInformation::Feature::Metered);
        QCOMPARE(QNetworkInformation::instance(), networkInformation);
        QCOMPARE(NetworkInformation::loadBackend(), networkInformation);
    }

    void isReachable_data()
    {
        QTest::addColumn<QNetworkInformation::Reachability>("reachability");
        QTest::addColumn<bool>("expected");

        QTest::newRow("online") << QNetworkInformation::Reachability::Online << true;
        QTest::newRow("site") << QNetworkInformation::Reachability::Site << true;
        QTest::newRow("local") << QNetworkInformation::Reachability::Local << true;
        QTest::newRow("disconnected") << QNetworkInformation::Reachability::Disconnected << false;
        QTest::newRow("unknown") << QNetworkInformation::Reachability::Unknown << false;
    }

    void isReachable()
    {
        QFETCH(QNetworkInformation::Reachability, reachability);
        QFETCH(bool, expected);

        QCOMPARE(NetworkInformation::isReachable(reachability), expected);
    }
};

QTEST_GUILESS_MAIN(TestNetworkInformation)
#include "testnetworkinformation.moc"
