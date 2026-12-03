/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "macOS/usernotificationpresentation.h"

#include <QtTest>

using namespace OCC;
using namespace OCC::Mac;
using namespace Qt::StringLiterals;

Q_DECLARE_METATYPE(OCC::Mac::UserNotification::Kind)
Q_DECLARE_METATYPE(OCC::Mac::UserNotification::Response)

namespace
{

constexpr auto accountId = "0"_L1;
constexpr auto otherAccountId = "1"_L1;
constexpr auto localFilePath = "/Users/alice/Nextcloud/report.pdf"_L1;

GuiNotificationContext
makeContext(const QString &account, const QString &source, const QString &itemId = {}, const QString &localPath = {}, const QUrl &link = {})
{
    GuiNotificationContext context;
    context.accountId = account;
    context.source = source;
    context.itemId = itemId;
    context.localPath = localPath;
    context.link = link;
    return context;
}

} // anonymous namespace

class TestMacUserNotificationPresentation : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void presentation_data()
    {
        QTest::addColumn<UserNotification::Kind>("kind");
        QTest::addColumn<GuiNotificationContext>("context");
        QTest::addColumn<QString>("expectedCategory");
        QTest::addColumn<QString>("expectedThread");
        QTest::addColumn<QString>("expectedRequest");

        const QUrl serverLink(u"https://cloud.example.com/index.php/f/42"_s);

        QTest::newRow("general without context") << UserNotification::Kind::General << GuiNotificationContext{} << QString(UserNotification::generalCategory)
                                                 << QString() << u"NCUserNotification"_s;
        QTest::newRow("general of an account") << UserNotification::Kind::General << makeContext(accountId, {}) << QString(UserNotification::generalCategory)
                                               << u"0"_s << u"NCUserNotification"_s;
        QTest::newRow("sync issue about an existing file")
            << UserNotification::Kind::General << makeContext(accountId, u"sync"_s, localFilePath, localFilePath)
            << QString(UserNotification::localFileCategory) << u"0/sync"_s << u"NCUserNotification/0/sync/"_s + localFilePath;
        QTest::newRow("sync issue about a missing file")
            << UserNotification::Kind::General << makeContext(accountId, u"sync"_s, localFilePath) << QString(UserNotification::generalCategory) << u"0/sync"_s
            << u"NCUserNotification/0/sync/"_s + localFilePath;
        QTest::newRow("server notification with link")
            << UserNotification::Kind::General << makeContext(accountId, u"files_sharing"_s, u"42"_s, {}, serverLink)
            << QString(UserNotification::webLinkCategory) << u"0/files_sharing"_s << u"NCUserNotification/0/files_sharing/42"_s;
        QTest::newRow("server notification without link")
            << UserNotification::Kind::General << makeContext(accountId, u"announcementcenter"_s, u"43"_s) << QString(UserNotification::generalCategory)
            << u"0/announcementcenter"_s << u"NCUserNotification/0/announcementcenter/43"_s;
        QTest::newRow("local file takes precedence over link")
            << UserNotification::Kind::General << makeContext(accountId, u"sync"_s, localFilePath, localFilePath, serverLink)
            << QString(UserNotification::localFileCategory) << u"0/sync"_s << u"NCUserNotification/0/sync/"_s + localFilePath;
        QTest::newRow("item without account or source") << UserNotification::Kind::General << makeContext({}, {}, u"44"_s)
                                                        << QString(UserNotification::generalCategory) << QString() << u"NCUserNotification/44"_s;
        QTest::newRow("update") << UserNotification::Kind::Update << GuiNotificationContext{} << QString(UserNotification::updateCategory) << QString()
                                << u"NCUpdateNotification"_s;
        QTest::newRow("talk message") << UserNotification::Kind::TalkMessage << makeContext(accountId, u"spreed"_s, u"abc123/7"_s)
                                      << QString(UserNotification::talkMessageCategory) << u"0/spreed"_s << u"NCTalkMessageNotification/0/spreed/abc123/7"_s;
        QTest::newRow("talk message without item") << UserNotification::Kind::TalkMessage << makeContext(accountId, u"spreed"_s)
                                                   << QString(UserNotification::talkMessageCategory) << u"0/spreed"_s << u"NCTalkMessageNotification"_s;
        QTest::newRow("talk message ignores link") << UserNotification::Kind::TalkMessage << makeContext(accountId, u"spreed"_s, u"abc123/7"_s, {}, serverLink)
                                                   << QString(UserNotification::talkMessageCategory) << u"0/spreed"_s
                                                   << u"NCTalkMessageNotification/0/spreed/abc123/7"_s;
    }

    void presentation()
    {
        QFETCH(UserNotification::Kind, kind);
        QFETCH(GuiNotificationContext, context);
        QFETCH(QString, expectedCategory);
        QFETCH(QString, expectedThread);
        QFETCH(QString, expectedRequest);

        const auto result = UserNotification::presentation(kind, context);

        QCOMPARE(result.categoryIdentifier, expectedCategory);
        QCOMPARE(result.threadIdentifier, expectedThread);
        QCOMPARE(result.requestIdentifier, expectedRequest);
    }

    void notificationsOfOneSourceStackInOneThread()
    {
        const auto first = UserNotification::presentation(UserNotification::Kind::General, makeContext(accountId, u"files_sharing"_s, u"42"_s));
        const auto second = UserNotification::presentation(UserNotification::Kind::General, makeContext(accountId, u"files_sharing"_s, u"43"_s));
        const auto otherSource = UserNotification::presentation(UserNotification::Kind::General, makeContext(accountId, u"spreed"_s, u"42"_s));
        const auto otherAccount = UserNotification::presentation(UserNotification::Kind::General, makeContext(otherAccountId, u"files_sharing"_s, u"42"_s));

        QCOMPARE(first.threadIdentifier, second.threadIdentifier);
        QVERIFY(first.requestIdentifier != second.requestIdentifier);
        QVERIFY(first.threadIdentifier != otherSource.threadIdentifier);
        QVERIFY(first.requestIdentifier != otherSource.requestIdentifier);
        QVERIFY(first.threadIdentifier != otherAccount.threadIdentifier);
        QVERIFY(first.requestIdentifier != otherAccount.requestIdentifier);
    }

    void response_data()
    {
        QTest::addColumn<QString>("category");
        QTest::addColumn<QString>("action");
        QTest::addColumn<UserNotification::Response>("expectedResponse");

        const auto clicked = QString();
        const auto dismissed = u"com.apple.UNNotificationDismissActionIdentifier"_s;

        QTest::newRow("update clicked") << QString(UserNotification::updateCategory) << clicked << UserNotification::Response::DownloadUpdate;
        QTest::newRow("update download") << QString(UserNotification::updateCategory) << QString(UserNotification::downloadUpdateAction)
                                         << UserNotification::Response::DownloadUpdate;
        QTest::newRow("update dismissed") << QString(UserNotification::updateCategory) << dismissed << UserNotification::Response::None;
        QTest::newRow("talk reply") << QString(UserNotification::talkMessageCategory) << QString(UserNotification::talkReplyAction)
                                    << UserNotification::Response::ReplyToTalkMessage;
        QTest::newRow("talk clicked") << QString(UserNotification::talkMessageCategory) << clicked << UserNotification::Response::None;
        QTest::newRow("file open") << QString(UserNotification::localFileCategory) << QString(UserNotification::openFileAction)
                                   << UserNotification::Response::OpenFile;
        QTest::newRow("file show in Finder") << QString(UserNotification::localFileCategory) << QString(UserNotification::showInFinderAction)
                                             << UserNotification::Response::ShowFileInFinder;
        QTest::newRow("file clicked") << QString(UserNotification::localFileCategory) << clicked << UserNotification::Response::ShowFileInFinder;
        QTest::newRow("file dismissed") << QString(UserNotification::localFileCategory) << dismissed << UserNotification::Response::None;
        QTest::newRow("link open") << QString(UserNotification::webLinkCategory) << QString(UserNotification::openLinkAction)
                                   << UserNotification::Response::OpenLink;
        QTest::newRow("link clicked") << QString(UserNotification::webLinkCategory) << clicked << UserNotification::Response::OpenLink;
        QTest::newRow("link with file action") << QString(UserNotification::webLinkCategory) << QString(UserNotification::openFileAction)
                                               << UserNotification::Response::None;
        QTest::newRow("general clicked") << QString(UserNotification::generalCategory) << clicked << UserNotification::Response::None;
        QTest::newRow("general dismissed") << QString(UserNotification::generalCategory) << dismissed << UserNotification::Response::None;
        QTest::newRow("unknown category") << u"UNKNOWN"_s << QString(UserNotification::openLinkAction) << UserNotification::Response::None;
    }

    void response()
    {
        QFETCH(QString, category);
        QFETCH(QString, action);
        QFETCH(UserNotification::Response, expectedResponse);

        QCOMPARE(UserNotification::response(category, action), expectedResponse);
    }
};

QTEST_GUILESS_MAIN(TestMacUserNotificationPresentation)
#include "testmacusernotificationpresentation.moc"
