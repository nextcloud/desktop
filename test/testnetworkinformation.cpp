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

        // Other users asking for different features get the backend that is already loaded.
        QNetworkInformation::loadBackendByFeatures(QNetworkInformation::Feature::Metered);
        QCOMPARE(QNetworkInformation::instance(), networkInformation);
        QCOMPARE(NetworkInformation::loadBackend(), networkInformation);
    }

#ifdef Q_OS_MACOS
    void nativeBackendReportsReachability()
    {
        QCOMPARE(NetworkInformation::loadBackend()->backendName(), u"applenetworkinformation"_s);
        QVERIFY(NetworkInformation::loadBackend()->supports(QNetworkInformation::Feature::Reachability));
    }
#endif

    void isReachable_data()
    {
        QTest::addColumn<QNetworkInformation::Reachability>("reachability");
        QTest::addColumn<bool>("expected");

        QTest::newRow("online") << QNetworkInformation::Reachability::Online << true;
        QTest::newRow("site") << QNetworkInformation::Reachability::Site << true;
        QTest::newRow("local") << QNetworkInformation::Reachability::Local << false;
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
