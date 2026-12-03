/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/filecomments/filecommentsmodel.h"
#include "gui/filecomments/filecommentsprotocol.h"

#include "syncenginetestutils.h"

#include <QAbstractItemModelTester>
#include <QDomDocument>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

const auto currentUser = u"bob"_s;
const auto fileId = u"123"_s;
const auto otherFileId = u"456"_s;
const auto newestCreationDateTime = u"Thu, 03 Dec 2026 10:05:00 GMT"_s;

QByteArray commentResponse(const QString &id,
                           const QString &verb,
                           const QString &creationDateTime,
                           const bool isUnread,
                           const QString &message,
                           const QByteArray &mentions = {})
{
    return QByteArrayLiteral("<d:response><d:href>/remote.php/dav/comments/files/123/") + id.toUtf8()
        + QByteArrayLiteral(
               "</d:href><d:propstat><d:prop>"
               "<oc:id>")
        + id.toUtf8()
        + QByteArrayLiteral(
               "</oc:id>"
               "<oc:parentId>0</oc:parentId>"
               "<oc:verb>")
        + verb.toUtf8()
        + QByteArrayLiteral(
               "</oc:verb>"
               "<oc:actorType>users</oc:actorType>"
               "<oc:actorId>alice</oc:actorId>"
               "<oc:creationDateTime>")
        + creationDateTime.toUtf8()
        + QByteArrayLiteral(
               "</oc:creationDateTime>"
               "<oc:objectType>files</oc:objectType>"
               "<oc:objectId>123</oc:objectId>"
               "<oc:message>")
        + message.toUtf8()
        + QByteArrayLiteral(
               "</oc:message>"
               "<oc:actorDisplayName>Alice Example</oc:actorDisplayName>"
               "<oc:isUnread>")
        + (isUnread ? "true" : "false")
        + QByteArrayLiteral(
               "</oc:isUnread>"
               "<oc:mentions>")
        + mentions
        + QByteArrayLiteral(
               "</oc:mentions>"
               "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>");
}

QByteArray multistatus(const QByteArray &responses)
{
    return QByteArrayLiteral(
               "<?xml version=\"1.0\"?>\n"
               "<d:multistatus xmlns:d=\"DAV:\" xmlns:s=\"http://sabredav.org/ns\" "
               "xmlns:oc=\"http://owncloud.org/ns\" xmlns:nc=\"http://nextcloud.org/ns\">")
        + responses + QByteArrayLiteral("</d:multistatus>");
}

const auto bobMention = QByteArrayLiteral(
    "<oc:mention><oc:mentionType>user</oc:mentionType>"
    "<oc:mentionId>bob</oc:mentionId>"
    "<oc:mentionDisplayName>Bob Builder</oc:mentionDisplayName></oc:mention>");

// Newest first, as sent by the server; the reaction is not a comment and must not be listed.
const auto reportWithUnreadComments =
    multistatus(commentResponse(u"3"_s, u"reaction"_s, newestCreationDateTime, true, u"👍"_s)
                + commentResponse(u"2"_s, u"comment"_s, u"Thu, 03 Dec 2026 10:00:00 GMT"_s, true, u"Please check this, @bob"_s, bobMention)
                + commentResponse(u"1"_s, u"comment"_s, u"Wed, 02 Dec 2026 09:00:00 GMT"_s, false, u"First &amp; foremost"_s));

const auto reportWithReadComments = multistatus(commentResponse(u"1"_s, u"comment"_s, u"Wed, 02 Dec 2026 09:00:00 GMT"_s, false, u"Seen already"_s));

struct RecordedRequest {
    QByteArray verb;
    QUrl url;
    QByteArray contentType;
    QByteArray body;
};

}

class TestFileCommentsModel : public QObject
{
    Q_OBJECT

    QScopedPointer<FakeQNAM> _fakeQnam;
    AccountPtr _account;
    QList<RecordedRequest> _requests;
    QByteArray _reportResponse;
    int _reportErrorCode = 0;
    int _postErrorCode = 0;

    [[nodiscard]] QList<RecordedRequest> requestsWithVerb(const QByteArray &verb) const
    {
        QList<RecordedRequest> result;
        std::copy_if(_requests.cbegin(), _requests.cend(), std::back_inserter(result), [&verb](const RecordedRequest &request) {
            return request.verb == verb;
        });
        return result;
    }

    static bool waitUntilIdle(FileCommentsModel &model)
    {
        return QTest::qWaitFor([&model] {
            return !model.busy();
        });
    }

    void setCommentsCapability(bool available)
    {
        _account->setCapabilities({{u"files"_s, QVariantMap{{u"comments"_s, available}}}});
    }

private Q_SLOTS:
    void initTestCase()
    {
        _fakeQnam.reset(new FakeQNAM({}));
        _fakeQnam->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *device) -> QNetworkReply * {
            const auto verb =
                op == QNetworkAccessManager::PostOperation ? QByteArray("POST") : request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            _requests.append(
                {verb, request.url(), request.header(QNetworkRequest::ContentTypeHeader).toByteArray(), device ? device->readAll() : QByteArray{}});

            if (verb == "REPORT") {
                if (_reportErrorCode != 0) {
                    return new FakeErrorReply(op, request, this, _reportErrorCode);
                }
                return new FakePayloadReply(op, request, _reportResponse, this);
            }
            if (verb == "POST") {
                if (_postErrorCode != 0) {
                    return new FakeErrorReply(op, request, this, _postErrorCode);
                }
                return new FakePayloadReply(op, request, {}, this);
            }
            if (verb == "PROPPATCH") {
                return new FakePayloadReply(op, request, multistatus({}), this);
            }
            return new FakeErrorReply(op, request, this, 405);
        });

        _account = Account::create();
        _account->setCredentials(new FakeCredentials{_fakeQnam.data()});
        _account->setUrl(QUrl(u"https://example.com/nextcloud"_s));
        _account->setDavUser(currentUser);
    }

    void init()
    {
        setCommentsCapability(true);
        _requests.clear();
        _reportResponse = reportWithUnreadComments;
        _reportErrorCode = 0;
        _postErrorCode = 0;
    }

    void testCommentsUrl()
    {
        QCOMPARE(FileCommentsProtocol::commentsUrl(QUrl(u"https://example.com/nextcloud"_s), fileId),
                 QUrl(u"https://example.com/nextcloud/remote.php/dav/comments/files/123"_s));
        QCOMPARE(FileCommentsProtocol::commentsUrl(QUrl(u"https://example.com/"_s), fileId), QUrl(u"https://example.com/remote.php/dav/comments/files/123"_s));
    }

    void testReportRequestBody()
    {
        QDomDocument document;
        QVERIFY(document.setContent(FileCommentsProtocol::reportRequestBody(FileCommentsProtocol::maxCommentsPerReport),
                                    QDomDocument::ParseOption::UseNamespaceProcessing));

        const auto root = document.documentElement();
        QCOMPARE(root.namespaceURI(), u"http://owncloud.org/ns"_s);
        QCOMPARE(root.localName(), u"filter-comments"_s);
        QCOMPARE(root.elementsByTagNameNS(u"http://owncloud.org/ns"_s, u"limit"_s).item(0).toElement().text(), u"100"_s);
        QCOMPARE(root.elementsByTagNameNS(u"http://owncloud.org/ns"_s, u"offset"_s).item(0).toElement().text(), u"0"_s);
    }

    void testReadMarkerRequestBody()
    {
        // The marker is server data and must be escaped, not inserted as markup.
        const auto marker = u"Thu, 03 Dec 2026 10:05:00 GMT<x/>&"_s;

        QDomDocument document;
        QVERIFY(document.setContent(FileCommentsProtocol::readMarkerRequestBody(marker), QDomDocument::ParseOption::UseNamespaceProcessing));

        const auto root = document.documentElement();
        QCOMPARE(root.namespaceURI(), u"DAV:"_s);
        QCOMPARE(root.localName(), u"propertyupdate"_s);
        const auto set = root.firstChildElement();
        QCOMPARE(set.localName(), u"set"_s);
        const auto prop = set.firstChildElement();
        QCOMPARE(prop.localName(), u"prop"_s);
        const auto readMarker = prop.firstChildElement();
        QCOMPARE(readMarker.namespaceURI(), u"http://owncloud.org/ns"_s);
        QCOMPARE(readMarker.localName(), u"readMarker"_s);
        QCOMPARE(readMarker.text(), marker);
        QVERIFY(readMarker.firstChildElement().isNull());
    }

    void testPostCommentRequestBody()
    {
        const auto message = u"Looks good \"to me\" 👍"_s;
        const auto json = QJsonDocument::fromJson(FileCommentsProtocol::postCommentRequestBody(message)).object();

        QCOMPARE(json.value("actorType"_L1).toString(), u"users"_s);
        QCOMPARE(json.value("verb"_L1).toString(), u"comment"_s);
        QCOMPARE(json.value("message"_L1).toString(), message);
        QCOMPARE(json.size(), 3);
    }

    void testParseReportResponse()
    {
        const auto comments = FileCommentsProtocol::parseReportResponse(reportWithUnreadComments);
        QVERIFY(comments);
        QCOMPARE(comments->size(), 3);

        const auto &mentioning = comments->at(1);
        QCOMPARE(mentioning.id, u"2"_s);
        QCOMPARE(mentioning.verb, u"comment"_s);
        QCOMPARE(mentioning.actorType, u"users"_s);
        QCOMPARE(mentioning.actorId, u"alice"_s);
        QCOMPARE(mentioning.actorDisplayName, u"Alice Example"_s);
        QCOMPARE(mentioning.message, u"Please check this, @bob"_s);
        QCOMPARE(mentioning.rawCreationDateTime, u"Thu, 03 Dec 2026 10:00:00 GMT"_s);
        QCOMPARE(mentioning.creationDateTime, QDateTime(QDate(2026, 12, 3), QTime(10, 0), QTimeZone::UTC));
        QVERIFY(mentioning.isUnread);
        QCOMPARE(mentioning.mentions.size(), 1);
        QCOMPARE(mentioning.mentions.first().type, u"user"_s);
        QCOMPARE(mentioning.mentions.first().id, u"bob"_s);
        QCOMPARE(mentioning.mentions.first().displayName, u"Bob Builder"_s);

        const auto &read = comments->at(2);
        QCOMPARE(read.message, u"First & foremost"_s);
        QVERIFY(!read.isUnread);
        QVERIFY(read.mentions.isEmpty());
    }

    void testParseReportResponseEdgeCases()
    {
        const auto empty = FileCommentsProtocol::parseReportResponse(multistatus({}));
        QVERIFY(empty);
        QVERIFY(empty->isEmpty());

        const auto withoutId = FileCommentsProtocol::parseReportResponse(
            multistatus("<d:response><d:href>/x</d:href><d:propstat><d:prop><oc:message>orphan</oc:message></d:prop></d:propstat></d:response>"));
        QVERIFY(withoutId);
        QVERIFY(withoutId->isEmpty());

        QVERIFY(!FileCommentsProtocol::parseReportResponse({}));
        QVERIFY(!FileCommentsProtocol::parseReportResponse("<html><body>Maintenance</body></html>"));
        QVERIFY(
            !FileCommentsProtocol::parseReportResponse(multistatus(commentResponse(u"1"_s, u"comment"_s, newestCreationDateTime, true, u"x"_s)).chopped(5)));
    }

    void testDisplayMessage_data()
    {
        QTest::addColumn<QString>("message");
        QTest::addColumn<QList<FileComment::Mention>>("mentions");
        QTest::addColumn<QString>("expected");

        const FileComment::Mention bob{u"user"_s, u"bob"_s, u"Bob Builder"_s};
        const FileComment::Mention bobby{u"user"_s, u"bobby"_s, u"Bobby Tables"_s};
        const FileComment::Mention spaced{u"user"_s, u"anna maria"_s, u"Anna Maria"_s};
        const FileComment::Mention group{u"group"_s, u"admins"_s, u"Administrators"_s};

        QTest::newRow("no mentions") << u"Hello @bob"_s << QList<FileComment::Mention>{} << u"Hello @bob"_s;
        QTest::newRow("bare") << u"Hello @bob!"_s << QList{bob} << u"Hello @Bob Builder!"_s;
        QTest::newRow("quoted") << u"Hi @\"anna maria\", see this"_s << QList{spaced} << u"Hi @Anna Maria, see this"_s;
        QTest::newRow("typed") << u"FYI @\"group/admins\""_s << QList{group} << u"FYI @Administrators"_s;
        QTest::newRow("longer ID with common prefix") << u"@bobby and @bob"_s << QList{bob, bobby} << u"@Bobby Tables and @Bob Builder"_s;
        QTest::newRow("not a mention of a longer ID") << u"@bobcat is not @bob"_s << QList{bob} << u"@bobcat is not @Bob Builder"_s;
        QTest::newRow("display name looks like a mention")
            << u"@bob @bobby"_s << QList<FileComment::Mention>{{u"user"_s, u"bob"_s, u"bobby"_s}, bobby} << u"@bobby @Bobby Tables"_s;
        QTest::newRow("missing display name") << u"Hello @bob"_s << QList<FileComment::Mention>{{u"user"_s, u"bob"_s, {}}} << u"Hello @bob"_s;
    }

    void testDisplayMessage()
    {
        QFETCH(QString, message);
        QFETCH(QList<FileComment::Mention>, mentions);
        QFETCH(QString, expected);

        FileComment comment;
        comment.message = message;
        comment.mentions = mentions;
        QCOMPARE(comment.displayMessage(), expected);
    }

    void testMentionsUser()
    {
        FileComment comment;
        QVERIFY(!comment.mentionsUser(currentUser));

        comment.mentions = {{u"group"_s, currentUser, u"A group named bob"_s}};
        QVERIFY(!comment.mentionsUser(currentUser));

        comment.mentions.append({u"user"_s, currentUser, u"Bob Builder"_s});
        QVERIFY(comment.mentionsUser(currentUser));
        QVERIFY(!comment.mentionsUser(u"alice"_s));
    }

    void testRefreshListsCommentsAndMarksThemRead()
    {
        FileCommentsModel model;
        QAbstractItemModelTester tester(&model);
        model.setAccount(_account);
        model.setFileId(fileId);
        QSignalSpy busySpy(&model, &FileCommentsModel::busyChanged);

        model.refresh();
        QVERIFY(model.busy());
        QVERIFY(QTest::qWaitFor([this] {
            return !requestsWithVerb("PROPPATCH").isEmpty();
        }));
        QVERIFY(waitUntilIdle(model));
        QCOMPARE(busySpy.count(), 2);

        const auto reports = requestsWithVerb("REPORT");
        QCOMPARE(reports.size(), 1);
        QCOMPARE(reports.first().url, QUrl(u"https://example.com/nextcloud/remote.php/dav/comments/files/123"_s));
        QVERIFY(reports.first().contentType.startsWith("application/xml"));
        QCOMPARE(reports.first().body, FileCommentsProtocol::reportRequestBody(FileCommentsProtocol::maxCommentsPerReport));

        QCOMPARE(model.rowCount(), 2);
        QCOMPARE(model.unreadCount(), 1);
        QVERIFY(!model.hasOlderComments());
        QVERIFY(model.errorMessage().isEmpty());

        const auto newest = model.index(0);
        QCOMPARE(newest.data(FileCommentsModel::AuthorRole).toString(), u"Alice Example"_s);
        QCOMPARE(newest.data(FileCommentsModel::MessageRole).toString(), u"Please check this, @Bob Builder"_s);
        QCOMPARE(newest.data(FileCommentsModel::CreationDateTimeRole).toDateTime(), QDateTime(QDate(2026, 12, 3), QTime(10, 0), QTimeZone::UTC));
        QVERIFY(!newest.data(FileCommentsModel::TimeAgoRole).toString().isEmpty());
        QVERIFY(newest.data(FileCommentsModel::IsUnreadRole).toBool());
        QVERIFY(newest.data(FileCommentsModel::MentionsCurrentUserRole).toBool());

        const auto older = model.index(1);
        QCOMPARE(older.data(FileCommentsModel::MessageRole).toString(), u"First & foremost"_s);
        QVERIFY(!older.data(FileCommentsModel::IsUnreadRole).toBool());
        QVERIFY(!older.data(FileCommentsModel::MentionsCurrentUserRole).toBool());

        // Everything up to the newest entry, including the reaction, is marked as read.
        const auto proppatches = requestsWithVerb("PROPPATCH");
        QCOMPARE(proppatches.size(), 1);
        QCOMPARE(proppatches.first().url, reports.first().url);
        QCOMPARE(proppatches.first().body, FileCommentsProtocol::readMarkerRequestBody(newestCreationDateTime));
    }

    void testRefreshWithoutUnreadCommentsDoesNotMarkRead()
    {
        _reportResponse = reportWithReadComments;
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);

        model.refresh();
        QVERIFY(waitUntilIdle(model));

        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(model.unreadCount(), 0);
        QVERIFY(requestsWithVerb("PROPPATCH").isEmpty());
    }

    void testRefreshReportsFullPage()
    {
        QByteArray responses;
        for (auto i = FileCommentsProtocol::maxCommentsPerReport; i > 0; --i) {
            responses += commentResponse(QString::number(i), u"comment"_s, newestCreationDateTime, false, u"comment"_s);
        }
        _reportResponse = multistatus(responses);
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);

        model.refresh();
        QVERIFY(waitUntilIdle(model));

        QCOMPARE(model.rowCount(), FileCommentsProtocol::maxCommentsPerReport);
        QVERIFY(model.hasOlderComments());
    }

    void testRefreshErrors_data()
    {
        QTest::addColumn<int>("errorCode");
        QTest::addColumn<QByteArray>("response");

        QTest::newRow("server error") << 500 << QByteArray{};
        QTest::newRow("invalid response") << 0 << QByteArray("<html>not DAV</html>");
    }

    void testRefreshErrors()
    {
        QFETCH(int, errorCode);
        QFETCH(QByteArray, response);
        _reportErrorCode = errorCode;
        _reportResponse = response;
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);
        QSignalSpy errorSpy(&model, &FileCommentsModel::errorMessageChanged);

        model.refresh();
        QVERIFY(waitUntilIdle(model));

        QCOMPARE(errorSpy.count(), 1);
        QVERIFY(!model.errorMessage().isEmpty());
        QCOMPARE(model.rowCount(), 0);
        QVERIFY(requestsWithVerb("PROPPATCH").isEmpty());

        // A successful retry clears the error.
        _reportErrorCode = 0;
        _reportResponse = reportWithReadComments;
        model.refresh();
        QVERIFY(waitUntilIdle(model));
        QVERIFY(model.errorMessage().isEmpty());
        QCOMPARE(model.rowCount(), 1);
    }

    void testRefreshRequiresAccountAndFileId()
    {
        FileCommentsModel model;
        model.refresh();
        model.setAccount(_account);
        model.refresh();
        model.postComment(u"Hello"_s);

        QVERIFY(!model.busy());
        QVERIFY(_requests.isEmpty());
    }

    void testRefreshWithoutCommentsCapabilityExplains()
    {
        setCommentsCapability(false);

        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);
        model.refresh();

        QVERIFY(!model.busy());
        QVERIFY(!model.errorMessage().isEmpty());
        QVERIFY(_requests.isEmpty());
    }

    void testFileChangeDropsRunningRequest()
    {
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);

        model.refresh();
        model.setFileId(otherFileId);
        QVERIFY(waitUntilIdle(model));

        QCOMPARE(requestsWithVerb("REPORT").size(), 1);
        QCOMPARE(model.rowCount(), 0);
        QCOMPARE(model.unreadCount(), 0);
        QVERIFY(requestsWithVerb("PROPPATCH").isEmpty());
    }

    void testPostComment()
    {
        _reportResponse = reportWithReadComments;
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);
        QSignalSpy postedSpy(&model, &FileCommentsModel::commentPosted);

        model.postComment(u"  Thanks, @alice!\n"_s);
        QVERIFY(model.busy());
        QVERIFY(postedSpy.wait());
        QVERIFY(waitUntilIdle(model));

        const auto posts = requestsWithVerb("POST");
        QCOMPARE(posts.size(), 1);
        QCOMPARE(posts.first().url, QUrl(u"https://example.com/nextcloud/remote.php/dav/comments/files/123"_s));
        QCOMPARE(posts.first().contentType, QByteArray("application/json"));
        QCOMPARE(posts.first().body, FileCommentsProtocol::postCommentRequestBody(u"Thanks, @alice!"_s));

        // The list is reloaded so that the new comment shows up.
        QCOMPARE(requestsWithVerb("REPORT").size(), 1);
        QCOMPARE(model.rowCount(), 1);
        QVERIFY(model.errorMessage().isEmpty());
    }

    void testPostEmptyCommentSendsNothing()
    {
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);

        model.postComment({});
        model.postComment(u" \n\t"_s);

        QVERIFY(!model.busy());
        QVERIFY(_requests.isEmpty());
    }

    void testPostCommentError()
    {
        _postErrorCode = 400;
        FileCommentsModel model;
        model.setAccount(_account);
        model.setFileId(fileId);
        QSignalSpy postedSpy(&model, &FileCommentsModel::commentPosted);

        model.postComment(u"Too long"_s);
        QVERIFY(waitUntilIdle(model));

        QCOMPARE(postedSpy.count(), 0);
        QVERIFY(!model.errorMessage().isEmpty());
        QVERIFY(requestsWithVerb("REPORT").isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestFileCommentsModel)
#include "testfilecommentsmodel.moc"
