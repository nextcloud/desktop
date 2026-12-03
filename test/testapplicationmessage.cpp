/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QUrl>
#include <QUrlQuery>
#include <QtTest>

#include "applicationmessage.h"

using namespace OCC;
using namespace Qt::StringLiterals;

class TestApplicationMessage : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void forwardOpenLocallyUrl_data()
    {
        QTest::addColumn<QString>("urlPath");
        QTest::addColumn<QString>("expectedPath");

        const auto czechPath = u"/P\u0159\u00EDloha/test.docx"_s;
        const auto asciiPath = u"/Priloha/test.docx"_s;
        const auto latin1Path = u"/Z\u00E1loha/test.docx"_s;
        QTest::newRow("literal Czech") << czechPath << czechPath;
        QTest::newRow("percent-encoded Czech") << u"/P%C5%99%C3%ADloha/test.docx"_s << czechPath;
        QTest::newRow("ASCII") << asciiPath << asciiPath;
        QTest::newRow("Latin-1") << latin1Path << latin1Path;
    }

    void forwardOpenLocallyUrl()
    {
        QFETCH(QString, urlPath);
        QFETCH(QString, expectedPath);

        constexpr auto tokenLength = 128;
        const auto token = QString(tokenLength, u'a');
        const auto accountPath = u"/user@cloud.example.test"_s;
        const auto prefix = u"MSG_PARSEOPTIONS:nextcloud|"_s;
        const auto message = prefix + u"nc://open"_s + accountPath + urlPath + u"?token="_s + token;
        const auto received = ApplicationMessage::decode(ApplicationMessage::encode(message));

        QVERIFY(received.startsWith(prefix));
        const auto url = QUrl(received.sliced(prefix.size()));
        QCOMPARE(url.path(), accountPath + expectedPath);
        QCOMPARE(QUrlQuery(url).queryItemValue(u"token"_s), token);
    }
};

QTEST_APPLESS_MAIN(TestApplicationMessage)

#include "testapplicationmessage.moc"
