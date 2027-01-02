/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2020 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QTimeZone>
#include <QtTest>

#include "libsync/cookiejar.h"

using namespace OCC;

class TestCookies : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testCookies()
    {
        QTemporaryDir tmp;
        const QString nonexistingPath = tmp.filePath("someNonexistingDir/test.db");
        QNetworkCookie cookieA = QNetworkCookie("foo", "bar");
        // Tomorrow at midnight UTC, independent of the test runner's local time zone.
        cookieA.setExpirationDate(QDateTime::currentDateTimeUtc().addDays(1).date().startOfDay(QTimeZone::utc()));
        const QList<QNetworkCookie> cookies = {cookieA, QNetworkCookie("foo2", "bar")};
        CookieJar jar;
        jar.setAllCookies(cookies);
        QCOMPARE(cookies, jar.allCookies());
        QVERIFY(jar.save(tmp.filePath("test.db")));
        // ensure we are able to create a cookie jar in a non exisitning folder (mkdir)
        QVERIFY(jar.save(nonexistingPath));

        CookieJar jar2;
        QVERIFY(jar2.restore(nonexistingPath));
        // here we should have  only cookieA as the second one was a session cookie
        QCOMPARE(QList<QNetworkCookie>{cookieA}, jar2.allCookies());

    }

};

QTEST_APPLESS_MAIN(TestCookies)
#include "testcookies.moc"
