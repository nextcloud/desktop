/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "talk/sendtotalkmodel.h"

#include "account.h"
#include "capabilities.h"
#include "common/syncjournalfilerecord.h"
#include "gui/systray.h"
#include "gui/tray/usermodel.h"
#include "syncenginetestutils.h"
#include "theme.h"

#include <QJsonDocument>
#include <QJsonObject>
#include <QQmlApplicationEngine>
#include <QQmlComponent>
#include <QQuickItem>
#include <QQuickWindow>
#include <QSignalSpy>
#include <QTest>
#include <QUrlQuery>

using namespace Qt::StringLiterals;

namespace
{

// Conversations as returned by GET ocs/v2.php/apps/spreed/api/v4/room
constexpr auto conversationsReply = R"({"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":[
    {"token":"older","displayName":"Older team","lastActivity":1000,"readOnly":0,"permissions":254,"avatarVersion":"a1"},
    {"token":"readonly","displayName":"Read-only","lastActivity":5000,"readOnly":1,"permissions":254,"avatarVersion":"a2"},
    {"token":"nochat","displayName":"No chat","lastActivity":4000,"readOnly":0,"permissions":126,"avatarVersion":"a3"},
    {"token":"federated","displayName":"Federated","lastActivity":3500,"readOnly":0,"permissions":254,"remoteServer":"other.example","avatarVersion":"a4"},
    {"token":"newest","displayName":"Design review","lastActivity":3000,"readOnly":0,"permissions":254,"avatarVersion":"a5"},
    {"token":"betatie","displayName":"Beta","lastActivity":2000,"readOnly":0,"permissions":254,"avatarVersion":"a6"},
    {"token":"alphatie","displayName":"alpha","lastActivity":2000,"readOnly":0,"permissions":254,"avatarVersion":"a7"}
]}})";

constexpr auto sharedWithMeReply = R"({"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":[]}})";

constexpr auto roomShareCreatedReply = R"({"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":
    {"id":"42","share_type":10,"share_with":"newest","share_with_displayname":"Design review","path":"/Documents/report.pdf","permissions":19}}})";

constexpr auto conversationNotFoundReply = R"({"ocs":{"meta":{"status":"failure","statuscode":404,"message":"Conversation not found"},"data":[]}})";
constexpr auto alreadySharedReply =
    R"({"ocs":{"meta":{"status":"failure","statuscode":403,"message":"Path is already shared with this conversation"},"data":[]}})";

constexpr auto roomShareType = "10"_L1;
constexpr auto sharedPath = "/Documents/report.pdf"_L1;

QVariantMap talkCapabilities(const QStringList &features)
{
    return {
        {u"files_sharing"_s, QVariantMap{{u"api_enabled"_s, true}}},
        {u"spreed"_s, QVariantMap{{u"features"_s, features}}},
    };
}

}

class TestSendToTalkModel : public QObject
{
    Q_OBJECT

    struct ShareRequest {
        int count = 0;
        QUrlQuery body;
    };

    QScopedPointer<FakeQNAM> _fakeQnam;
    OCC::AccountPtr _account;
    QByteArray _conversationsReply;
    int _conversationsHttpStatus = 200;
    int _conversationsRequestCount = 0;
    QUrlQuery _conversationsQuery;
    QByteArray _shareReply;
    int _shareHttpStatus = 200;
    ShareRequest _shareRequest;

    std::unique_ptr<OCC::SendToTalkModel> loadedModel()
    {
        auto model = std::make_unique<OCC::SendToTalkModel>();
        QSignalSpy busyChanged(model.get(), &OCC::SendToTalkModel::busyChanged);
        model->setServerPath(sharedPath);
        model->setAccount(_account);
        if (model->busy()) {
            [&] {
                QVERIFY(busyChanged.wait());
            }();
        }
        return model;
    }

    QStringList tokens(const OCC::SendToTalkModel &model) const
    {
        QStringList result;
        for (auto row = 0; row < model.rowCount(); ++row) {
            result.append(model.index(row).data(static_cast<int>(OCC::SendToTalkModel::Role::Token)).toString());
        }
        return result;
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);

        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", OCC::UserModel::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", OCC::Theme::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Systray", OCC::Systray::instance());
        qmlRegisterType<OCC::SendToTalkModel>("com.nextcloud.desktopclient", 1, 0, "SendToTalkModel");
        OCC::Systray::instance()->createTrayEngine();
    }

    void init()
    {
        _conversationsReply = conversationsReply;
        _conversationsHttpStatus = 200;
        _conversationsRequestCount = 0;
        _conversationsQuery.clear();
        _shareReply = roomShareCreatedReply;
        _shareHttpStatus = 200;
        _shareRequest = {};

        _fakeQnam.reset(new FakeQNAM({}));
        _fakeQnam->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *device) -> QNetworkReply * {
            const auto path = request.url().path();
            const auto verb = op == QNetworkAccessManager::PostOperation ? "POST"_ba : request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (path == "/ocs/v2.php/apps/spreed/api/v4/room"_L1) {
                ++_conversationsRequestCount;
                _conversationsQuery = QUrlQuery(request.url());
                if (_conversationsHttpStatus != 200) {
                    return new FakeErrorReply(op, request, this, _conversationsHttpStatus);
                }
                return new FakePayloadReply(op, request, _conversationsReply, this);
            }
            if (path == "/ocs/v2.php/apps/files_sharing/api/v1/shares"_L1 && verb == "GET"_ba) {
                return new FakePayloadReply(op, request, sharedWithMeReply, this);
            }
            if (path == "/ocs/v2.php/apps/files_sharing/api/v1/shares"_L1 && verb == "POST"_ba) {
                ++_shareRequest.count;
                device->open(QIODevice::ReadOnly);
                _shareRequest.body = QUrlQuery(QString::fromUtf8(device->readAll()));
                device->close();
                if (_shareHttpStatus != 200) {
                    return new FakeErrorReply(op, request, this, _shareHttpStatus, _shareReply);
                }
                return new FakePayloadReply(op, request, _shareReply, this);
            }
            return new FakeErrorReply(op, request, this, 404);
        });

        _account = OCC::Account::create();
        _account->setCredentials(new FakeCredentials{_fakeQnam.data()});
        _account->setUrl(QUrl(u"http://example.de"_s));
        _account->setCapabilities(talkCapabilities({u"conversation-v4"_s, u"chat-permission"_s, u"avatar"_s, u"media-caption"_s}));
    }

    void testConversations_filteredAndSortedByLastActivity()
    {
        const auto model = loadedModel();

        QCOMPARE(_conversationsRequestCount, 1);
        QCOMPARE(_conversationsQuery.queryItemValue(u"noStatusUpdate"_s), u"1"_s);
        QCOMPARE(tokens(*model), QStringList({u"newest"_s, u"alphatie"_s, u"betatie"_s, u"older"_s}));
        QVERIFY(model->errorMessage().isEmpty());

        const auto first = model->index(0);
        QCOMPARE(first.data(static_cast<int>(OCC::SendToTalkModel::Role::DisplayName)).toString(), u"Design review"_s);
        QCOMPARE(first.data(static_cast<int>(OCC::SendToTalkModel::Role::AvatarUrl)).toString(),
                 u"http://example.de/ocs/v2.php/apps/spreed/api/v1/room/newest/avatar?v=a5"_s);
    }

    void testConversations_withoutChatPermissionFeature_keepsConversationsWithoutChatBit()
    {
        _account->setCapabilities(talkCapabilities({u"conversation-v4"_s}));
        const auto model = loadedModel();

        QCOMPARE(tokens(*model), QStringList({u"nochat"_s, u"newest"_s, u"alphatie"_s, u"betatie"_s, u"older"_s}));
        QVERIFY(model->index(0).data(static_cast<int>(OCC::SendToTalkModel::Role::AvatarUrl)).toString().isEmpty());
        QVERIFY(!model->captionSupported());
    }

    void testConversations_filterTextMatchesCaseInsensitively()
    {
        const auto model = loadedModel();

        model->setFilterText(u"DESIGN"_s);
        QCOMPARE(tokens(*model), QStringList({u"newest"_s}));

        model->setFilterText(u"nothing like this"_s);
        QCOMPARE(model->rowCount(), 0);

        model->setFilterText({});
        QCOMPARE(model->rowCount(), 4);
    }

    void testConversations_serverError_showsErrorAndNoConversations()
    {
        _conversationsHttpStatus = 500;
        const auto model = loadedModel();

        QCOMPARE(_conversationsRequestCount, 1);
        QCOMPARE(model->rowCount(), 0);
        QVERIFY(!model->busy());
        QVERIFY(!model->errorMessage().isEmpty());
    }

    void testConversations_malformedReply_listsNothing()
    {
        _conversationsReply = R"({"ocs":{"meta":{"statuscode":200},"data":{"token":"notalist"}}})";
        const auto model = loadedModel();

        QCOMPARE(model->rowCount(), 0);
        QVERIFY(!model->busy());
    }

    void testConversations_talkWithoutConversationsV4_sendsNoRequest()
    {
        _account->setCapabilities(talkCapabilities({u"chat-v2"_s}));
        const auto model = loadedModel();

        QCOMPARE(_conversationsRequestCount, 0);
        QCOMPARE(model->rowCount(), 0);
        QVERIFY(!model->busy());
        QVERIFY(!OCC::SendToTalkModel::serverSupportsSendingToTalk(_account->capabilities()));
        QVERIFY(!model->errorMessage().isEmpty());
    }

    void testShareFile_sendsRoomShareWithCaption()
    {
        const auto model = loadedModel();
        QSignalSpy fileShared(model.get(), &OCC::SendToTalkModel::fileShared);

        model->shareFile(u"newest"_s, u"  Please review  "_s);
        QVERIFY(model->busy());
        QVERIFY(fileShared.wait());

        QCOMPARE(_shareRequest.count, 1);
        QCOMPARE(_shareRequest.body.queryItemValue(u"shareType"_s), roomShareType);
        QCOMPARE(_shareRequest.body.queryItemValue(u"shareWith"_s), u"newest"_s);
        QCOMPARE(_shareRequest.body.queryItemValue(u"path"_s, QUrl::FullyDecoded), sharedPath);
        const auto talkMetaData = QJsonDocument::fromJson(_shareRequest.body.queryItemValue(u"talkMetaData"_s, QUrl::FullyDecoded).toUtf8()).object();
        QCOMPARE(talkMetaData.value("caption"_L1).toString(), u"Please review"_s);

        QCOMPARE(fileShared.first().at(0).toString(), u"Design review"_s);
        QCOMPARE(fileShared.first().at(1).toUrl(), QUrl(u"http://example.de/index.php/call/newest"_s));
        QVERIFY(!model->busy());
        QVERIFY(model->errorMessage().isEmpty());
    }

    void testShareFile_withoutCaptionSupportOrText_omitsTalkMetaData_data()
    {
        QTest::addColumn<QStringList>("features");
        QTest::addColumn<QString>("caption");

        QTest::newRow("no media-caption feature") << QStringList({u"conversation-v4"_s}) << u"Hello"_s;
        QTest::newRow("blank caption") << QStringList({u"conversation-v4"_s, u"media-caption"_s}) << u"   "_s;
    }

    void testShareFile_withoutCaptionSupportOrText_omitsTalkMetaData()
    {
        QFETCH(QStringList, features);
        QFETCH(QString, caption);

        _account->setCapabilities(talkCapabilities(features));
        const auto model = loadedModel();
        QSignalSpy fileShared(model.get(), &OCC::SendToTalkModel::fileShared);

        model->shareFile(u"newest"_s, caption);
        QVERIFY(fileShared.wait());

        QCOMPARE(_shareRequest.body.queryItemValue(u"shareType"_s), roomShareType);
        QVERIFY(!_shareRequest.body.hasQueryItem(u"talkMetaData"_s));
    }

    void testShareFile_unknownConversation_sendsNothing()
    {
        const auto model = loadedModel();

        model->shareFile(u"readonly"_s, {});

        QVERIFY(!model->busy());
        QCOMPARE(_shareRequest.count, 0);
    }

    void testShareFile_conversationBecameReadOnly_showsError()
    {
        _shareHttpStatus = 404;
        _shareReply = conversationNotFoundReply;
        const auto model = loadedModel();
        QSignalSpy fileShared(model.get(), &OCC::SendToTalkModel::fileShared);
        QSignalSpy errorChanged(model.get(), &OCC::SendToTalkModel::errorMessageChanged);

        model->shareFile(u"newest"_s, {});
        QVERIFY(errorChanged.wait());

        QCOMPARE(_shareRequest.count, 1);
        QVERIFY(model->errorMessage().contains(u"Design review"_s));
        QVERIFY(!model->busy());
        QCOMPARE(fileShared.count(), 0);
    }

    void testShareFile_alreadyShared_showsServerMessage()
    {
        _shareHttpStatus = 403;
        _shareReply = alreadySharedReply;
        const auto model = loadedModel();
        QSignalSpy errorChanged(model.get(), &OCC::SendToTalkModel::errorMessageChanged);

        model->shareFile(u"newest"_s, {});
        QVERIFY(errorChanged.wait());

        QCOMPARE(model->errorMessage(), u"Path is already shared with this conversation"_s);
        QVERIFY(!model->busy());
    }

    void testDialog_listsConversationsAndSharesSelectedOne()
    {
        QQmlComponent component(OCC::Systray::instance()->trayEngine(), u"qrc:/qml/src/gui/talk/SendToTalkDialog.qml"_s);
        QVERIFY2(!component.isError(), qPrintable(component.errorString()));

        const auto dialog = std::unique_ptr<QObject>(component.createWithInitialProperties({
            {u"account"_s, QVariant::fromValue(_account)},
            {u"localPath"_s, u"/home/user/Nextcloud/Documents/report.pdf"_s},
            {u"serverPath"_s, QString(sharedPath)},
        }));
        QVERIFY2(dialog, qPrintable(component.errorString()));
        QVERIFY(qobject_cast<QQuickWindow *>(dialog.get()));
        QCOMPARE(dialog->property("title").toString(), u"Send \"report.pdf\" to Talk"_s);

        const auto model = dialog->findChild<OCC::SendToTalkModel *>();
        QVERIFY(model);
        QTRY_COMPARE(model->rowCount(), 4);
        QCOMPARE(model->serverPath(), sharedPath);

        const auto messageField = dialog->findChild<QObject *>(u"messageField"_s);
        QVERIFY(messageField);
        QVERIFY(messageField->property("visible").toBool());

        dialog->setProperty("selectedToken", u"newest"_s);

        // Only the selected conversation shows the selection indicator and the accent border.
        const auto conversationList = dialog->findChild<QQuickItem *>(u"conversationList"_s);
        QVERIFY(conversationList);
        const auto selectionShown = [conversationList](int row) {
            QQuickItem *delegate = nullptr;
            QMetaObject::invokeMethod(conversationList, "itemAtIndex", Q_RETURN_ARG(QQuickItem *, delegate), Q_ARG(int, row));
            const auto indicator = delegate ? delegate->findChild<QQuickItem *>(u"selectionIndicator"_s) : nullptr;
            const auto background = delegate ? delegate->property("background").value<QQuickItem *>() : nullptr;
            if (!indicator || indicator->childItems().isEmpty() || !background) {
                return std::optional<std::pair<bool, bool>>{};
            }
            const auto borderColor = [](const QQuickItem *item) {
                return item->property("border").value<QObject *>()->property("color").value<QColor>();
            };
            const auto accentBorder = borderColor(background) == borderColor(indicator);
            return std::optional{std::pair{indicator->childItems().constFirst()->isVisible(), accentBorder}};
        };
        const auto selectedRow = selectionShown(0);
        const auto otherRow = selectionShown(1);
        QVERIFY(selectedRow && otherRow);
        QVERIFY(selectedRow->first);
        QVERIFY(selectedRow->second);
        QVERIFY(!otherRow->first);
        QVERIFY(!otherRow->second);

        messageField->setProperty("text", u"Have a look"_s);
        QVERIFY(QMetaObject::invokeMethod(dialog.get(), "shareToSelectedConversation"));

        QTRY_VERIFY(dialog->property("shared").toBool());
        QCOMPARE(dialog->property("sharedConversationName").toString(), u"Design review"_s);
        QCOMPARE(dialog->property("sharedConversationUrl").toUrl(), QUrl(u"http://example.de/index.php/call/newest"_s));
        QCOMPARE(_shareRequest.body.queryItemValue(u"shareWith"_s), u"newest"_s);
        QVERIFY(_shareRequest.body.queryItemValue(u"talkMetaData"_s, QUrl::FullyDecoded).contains(u"Have a look"_s));
    }

    void testCanSendToTalk_data()
    {
        QTest::addColumn<QVariantMap>("capabilities");
        QTest::addColumn<QByteArray>("path");
        QTest::addColumn<QString>("remotePermissions");
        QTest::addColumn<bool>("encrypted");
        QTest::addColumn<bool>("expected");

        const auto talk = talkCapabilities({u"conversation-v4"_s});
        const QVariantMap sharingWithoutTalk{{u"files_sharing"_s, QVariantMap{{u"api_enabled"_s, true}}}};
        const auto reshareable = u"RGDNVW"_s;
        const auto notReshareable = u"GDNVW"_s;

        QTest::newRow("reshareable file") << talk << "Documents/report.pdf"_ba << reshareable << false << true;
        QTest::newRow("unknown permissions") << talk << "Documents/report.pdf"_ba << QString() << false << true;
        QTest::newRow("resharing not allowed") << talk << "Documents/report.pdf"_ba << notReshareable << false << false;
        QTest::newRow("not synced yet") << talk << QByteArray() << reshareable << false << false;
        QTest::newRow("end-to-end encrypted") << talk << "Secret/report.pdf"_ba << reshareable << true << false;
        QTest::newRow("talk not enabled") << sharingWithoutTalk << "Documents/report.pdf"_ba << reshareable << false << false;
        QTest::newRow("talk without conversations v4") << talkCapabilities({u"chat-v2"_s}) << "Documents/report.pdf"_ba << reshareable << false << false;
        QTest::newRow("sharing API disabled") << QVariantMap{{u"files_sharing"_s, QVariantMap{{u"api_enabled"_s, false}}},
                                                             {u"spreed"_s, talk.value(u"spreed"_s)}}
                                              << "Documents/report.pdf"_ba << reshareable << false << false;
    }

    void testCanSendToTalk()
    {
        QFETCH(QVariantMap, capabilities);
        QFETCH(QByteArray, path);
        QFETCH(QString, remotePermissions);
        QFETCH(bool, encrypted);
        QFETCH(bool, expected);

        OCC::SyncJournalFileRecord record;
        record._path = path;
        if (!remotePermissions.isNull()) {
            record._remotePerm = OCC::RemotePermissions::fromServerString(remotePermissions);
        }
        if (encrypted) {
            record._e2eEncryptionStatus = OCC::SyncJournalFileRecord::EncryptionStatus::Encrypted;
        }

        QCOMPARE(OCC::SendToTalkModel::canSendToTalk(OCC::Capabilities(capabilities), record), expected);
    }
};

QTEST_MAIN(TestSendToTalkModel)
#include "testsendtotalkmodel.moc"
