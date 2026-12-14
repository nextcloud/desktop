/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>

#include "archive/anonymizer.h"

using namespace OCC;

class TestAnonymizer : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testUserConsistency()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        const auto first = anonymizer.anonymizeText(QStringLiteral("username"));
        const auto second = anonymizer.anonymizeText(QStringLiteral("username"));
        QCOMPARE(first, QStringLiteral("user1"));
        QCOMPARE(second, first);
    }

    void testUsersAreDistinct()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedUser(QStringLiteral("otheruser"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("username")), QStringLiteral("user1"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("otheruser")), QStringLiteral("user2"));
    }

    void testServerUrlHostRewritten()
    {
        Anonymizer anonymizer;
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("GET https://cloud.example.com/remote.php/dav")),
                 QStringLiteral("GET https://server1.example/remote.php/dav"));
    }

    void testMappingIsPopulated()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.anonymizeText(QStringLiteral("username"));
        const auto table = anonymizer.mapping();
        QVERIFY(table.contains(QStringLiteral("username")));
        QCOMPARE(table.value(QStringLiteral("username")), QStringLiteral("user1"));
    }
};

QTEST_GUILESS_MAIN(TestAnonymizer)
#include "testanonymizer.moc"
