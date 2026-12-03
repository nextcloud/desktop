/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/krunner/krunnerfilematcher.h"
#include "gui/krunner/krunnerservice.h"

#include "account.h"
#include "config.h"
#include "configfile.h"
#include "folderman.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

#include <QDBusMetaType>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusServer>
#include <QDesktopServices>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

constexpr auto krunnerInterface = "org.kde.krunner1"_L1;
constexpr auto replyTimeoutMs = 5000;
constexpr auto activationToken = "token-123"_L1;
constexpr auto debounceInterval = std::chrono::milliseconds(200);
constexpr auto slowReplyMs = 1000;
const auto webUrl = QUrl(u"https://cloud.example/index.php/f/1"_s);
const QString virtualFilePath = u"Docs/virtual.pdf"_s + QStringLiteral(APPLICATION_DOTVIRTUALFILE_SUFFIX);

QByteArray searchReply()
{
    const auto entry = QJsonObject{
        {u"title"_s, u"report.pdf"_s},
        {u"resourceUrl"_s, webUrl.toString()},
        {u"icon"_s, u"icon-pdf"_s},
        {u"subline"_s, u"in Docs"_s},
        {u"attributes"_s, QJsonObject{{u"path"_s, u"/Docs/report.pdf"_s}}},
    };
    return QJsonDocument(QJsonObject{
                             {u"ocs"_s,
                              QJsonObject{
                                  {u"meta"_s, QJsonObject{{u"status"_s, u"ok"_s}, {u"statuscode"_s, 200}}},
                                  {u"data"_s, QJsonObject{{u"entries"_s, QJsonArray{entry}}}},
                              }},
                         })
        .toJson(QJsonDocument::Compact);
}

}

class TestKRunnerService : public QObject
{
    Q_OBJECT

public:
    QList<QUrl> openedUrls;
    QList<QByteArray> activationTokensAtOpen;

public Q_SLOTS:
    void openUrl(const QUrl &url)
    {
        openedUrls.append(url);
        activationTokensAtOpen.append(qgetenv("XDG_ACTIVATION_TOKEN"));
    }

private:
    QTemporaryDir _configDir;
    QTemporaryDir _syncDir;
    QDir _localRoot;
    QScopedPointer<FakeQNAM> _qnam;
    AccountStatePtr _accountState;
    QList<QUrl> _requests;
    int _replyDelayMs = 0;
    QScopedPointer<KRunnerService> _service;
    QScopedPointer<QDBusServer> _dbusServer;
    QDBusConnection _client{u"unconnected"_s};

    QDBusPendingCall callAsync(const QString &method, const QVariantList &arguments = {})
    {
        auto call = QDBusMessage::createMethodCall(QString(), KRunnerService::objectPath(), krunnerInterface, method);
        call.setArguments(arguments);
        return _client.asyncCall(call, replyTimeoutMs);
    }

    QString matchIdFor(const QString &serverPath, const QString &accountId = u"1"_s)
    {
        return KRunnerFileMatcher::matchId({.accountId = accountId, .serverPath = serverPath, .webUrl = webUrl});
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });
        QVERIFY(_configDir.isValid());
        QVERIFY(_syncDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
        FolderMan::resetInstance();

        _qnam.reset(new FakeQNAM({}));
        _qnam->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            _requests.append(request.url());
            return new FakePayloadReply(op, request, searchReply(), _replyDelayMs, _qnam.data());
        });
        const auto account = Account::create();
        account->setProperty("id", u"1"_s);
        account->setCredentials(new FakeCredentials{_qnam.data()});
        account->setUrl(QUrl(u"https://cloud.example"_s));
        _accountState = AccountStatePtr(new FakeAccountState(account));

        QVERIFY(QDir(_syncDir.path()).mkpath(u"Docs"_s));
        for (const auto &fileName : {u"Docs/report.pdf"_s, virtualFilePath}) {
            QFile file(_syncDir.filePath(fileName));
            QVERIFY(file.open(QFile::WriteOnly));
        }
        auto definition = folderDefinition(_syncDir.path());
        definition.targetPath = u"/"_s;
        const auto folder = FolderMan::instance()->addFolder(_accountState.data(), definition);
        QVERIFY(folder);
        folder->setSyncPaused(true);
        _localRoot = QDir(folder->cleanPath());

        QDesktopServices::setUrlHandler(u"file"_s, this, "openUrl");
        QDesktopServices::setUrlHandler(u"https"_s, this, "openUrl");

        _service.reset(new KRunnerService(
            [this] {
                return QList<AccountStatePtr>{_accountState};
            },
            debounceInterval));
        _dbusServer.reset(new QDBusServer);
        QVERIFY(_dbusServer->isConnected());
        auto registered = false;
        connect(_dbusServer.data(), &QDBusServer::newConnection, this, [this, &registered](const QDBusConnection &connection) {
            registered = _service->registerObject(connection);
        });
        _client = QDBusConnection::connectToPeer(_dbusServer->address(), u"krunner-test-client"_s);
        QVERIFY(_client.isConnected());
        QTRY_VERIFY_WITH_TIMEOUT(registered, replyTimeoutMs);
    }

    void cleanupTestCase()
    {
        QDBusConnection::disconnectFromPeer(u"krunner-test-client"_s);
        QDesktopServices::unsetUrlHandler(u"file"_s);
        QDesktopServices::unsetUrlHandler(u"https"_s);
        FolderMan::instance()->unloadAndDeleteAllFolders();
        ConfigFile::setDeviceSourcesFactory({});
    }

    void init()
    {
        openedUrls.clear();
        activationTokensAtOpen.clear();
        _requests.clear();
        _replyDelayMs = 0;
    }

    void testDBusSignatures()
    {
        QCOMPARE(QString::fromLatin1(QDBusMetaType::typeToSignature(QMetaType::fromType<QList<KRunnerMatch>>())), u"a(sssida{sv})"_s);
        QCOMPARE(QString::fromLatin1(QDBusMetaType::typeToSignature(QMetaType::fromType<QList<KRunnerAction>>())), u"a(sss)"_s);
    }

    void testActions()
    {
        QDBusPendingReply<QList<KRunnerAction>> reply = callAsync(u"Actions"_s);
        QTRY_VERIFY_WITH_TIMEOUT(reply.isFinished(), replyTimeoutMs);
        QVERIFY2(reply.isValid(), qPrintable(reply.error().message()));

        const auto actions = reply.value();
        QCOMPARE(actions.size(), 2);
        QCOMPARE(actions.at(0).id, QString(KRunnerFileMatcher::openContainingFolderActionId));
        QCOMPARE(actions.at(1).id, QString(KRunnerFileMatcher::openInBrowserActionId));
        for (const auto &action : actions) {
            QVERIFY(!action.text.isEmpty());
            QVERIFY(!action.iconName.isEmpty());
        }
    }

    void testMatchShortQuery()
    {
        QDBusPendingReply<QList<KRunnerMatch>> reply = callAsync(u"Match"_s, {u"re"_s});
        QTRY_VERIFY_WITH_TIMEOUT(reply.isFinished(), replyTimeoutMs);
        QVERIFY2(reply.isValid(), qPrintable(reply.error().message()));
        QVERIFY(reply.value().isEmpty());
        QVERIFY(_requests.isEmpty());
    }

    void testMatchSearchesServer()
    {
        QDBusPendingReply<QList<KRunnerMatch>> reply = callAsync(u"Match"_s, {u"report"_s});
        QTRY_VERIFY_WITH_TIMEOUT(reply.isFinished(), replyTimeoutMs);
        QVERIFY2(reply.isValid(), qPrintable(reply.error().message()));

        QCOMPARE(_requests.size(), 1);
        QCOMPARE(QUrlQuery(_requests.first()).queryItemValue(u"term"_s), u"report"_s);
        const auto matches = reply.value();
        QCOMPARE(matches.size(), 1);
        QCOMPARE(matches.first().text, u"report.pdf"_s);
        QCOMPARE(matches.first().categoryRelevance, KRunnerFileMatcher::exactCategoryRelevance);
        QCOMPARE(matches.first().properties.value(u"subtext"_s).toString(), u"in Docs"_s);
        QCOMPARE(matches.first().id, matchIdFor(u"/Docs/report.pdf"_s));
    }

    void testMatchDebouncesTyping()
    {
        QList<QDBusPendingReply<QList<KRunnerMatch>>> superseded;
        for (const auto &query : {u"rep"_s, u"repo"_s, u"repor"_s}) {
            superseded.append(callAsync(u"Match"_s, {query}));
        }
        QDBusPendingReply<QList<KRunnerMatch>> latest = callAsync(u"Match"_s, {u"report"_s});
        QTRY_VERIFY_WITH_TIMEOUT(latest.isFinished(), replyTimeoutMs);
        QVERIFY2(latest.isValid(), qPrintable(latest.error().message()));
        QCOMPARE(latest.value().size(), 1);

        for (auto &reply : superseded) {
            QTRY_VERIFY_WITH_TIMEOUT(reply.isFinished(), replyTimeoutMs);
            QVERIFY2(reply.isValid(), qPrintable(reply.error().message()));
            QVERIFY(reply.value().isEmpty());
        }
        QCOMPARE(_requests.size(), 1);
        QCOMPARE(QUrlQuery(_requests.first()).queryItemValue(u"term"_s), u"report"_s);
    }

    void testMatchAfterDebounceSendsNewRequest()
    {
        QDBusPendingReply<QList<KRunnerMatch>> first = callAsync(u"Match"_s, {u"report"_s});
        QTRY_VERIFY_WITH_TIMEOUT(first.isFinished(), replyTimeoutMs);
        QCOMPARE(first.value().size(), 1);

        QDBusPendingReply<QList<KRunnerMatch>> second = callAsync(u"Match"_s, {u"report"_s});
        QTRY_VERIFY_WITH_TIMEOUT(second.isFinished(), replyTimeoutMs);
        QVERIFY2(second.isValid(), qPrintable(second.error().message()));
        QCOMPARE(second.value().size(), 1);
        QCOMPARE(_requests.size(), 2);
    }

    void testMatchSupersedesRunningSearch()
    {
        _replyDelayMs = slowReplyMs;
        QDBusPendingReply<QList<KRunnerMatch>> first = callAsync(u"Match"_s, {u"report"_s});
        QTRY_COMPARE_WITH_TIMEOUT(_requests.size(), 1, replyTimeoutMs);

        QDBusPendingReply<QList<KRunnerMatch>> second = callAsync(u"Match"_s, {u"annual"_s});
        QTRY_VERIFY_WITH_TIMEOUT(first.isFinished(), replyTimeoutMs);
        QVERIFY2(first.isValid(), qPrintable(first.error().message()));
        QVERIFY(first.value().isEmpty());
        QVERIFY(!second.isFinished());

        QTRY_VERIFY_WITH_TIMEOUT(second.isFinished(), replyTimeoutMs);
        QVERIFY2(second.isValid(), qPrintable(second.error().message()));
        QCOMPARE(second.value().size(), 1);
        QCOMPARE(_requests.size(), 2);
        QCOMPARE(QUrlQuery(_requests.last()).queryItemValue(u"term"_s), u"annual"_s);
    }

    void testShortMatchCancelsPendingSearch()
    {
        QDBusPendingReply<QList<KRunnerMatch>> first = callAsync(u"Match"_s, {u"report"_s});
        QDBusPendingReply<QList<KRunnerMatch>> shortQuery = callAsync(u"Match"_s, {u"re"_s});
        QTRY_VERIFY_WITH_TIMEOUT(first.isFinished() && shortQuery.isFinished(), replyTimeoutMs);
        QVERIFY(first.isValid() && first.value().isEmpty());
        QVERIFY(shortQuery.isValid() && shortQuery.value().isEmpty());

        QTest::qWait(static_cast<int>((2 * debounceInterval).count()));
        QVERIFY(_requests.isEmpty());
    }

    void testRunOpensLocalFile()
    {
        _service->SetActivationToken(activationToken);
        _service->Run(matchIdFor(u"/Docs/report.pdf"_s), {});
        QCOMPARE(openedUrls, QList<QUrl>{QUrl::fromLocalFile(_localRoot.filePath(u"Docs/report.pdf"_s))});
        QCOMPARE(activationTokensAtOpen, QList<QByteArray>{QByteArray(activationToken.data())});
        QVERIFY(qgetenv("XDG_ACTIVATION_TOKEN").isEmpty());

        _service->Run(matchIdFor(u"/Docs/report.pdf"_s), KRunnerFileMatcher::openContainingFolderActionId);
        QCOMPARE(openedUrls.last(), QUrl::fromLocalFile(_localRoot.filePath(u"Docs"_s)));
        QVERIFY(activationTokensAtOpen.last().isEmpty());
    }

    void testRunHydratesVirtualFile()
    {
        QSignalSpy spy(_service.data(), &KRunnerService::openVirtualFileRequested);
        _service->Run(matchIdFor(u"/Docs/virtual.pdf"_s), {});
        QCOMPARE(spy.count(), 1);
        QCOMPARE(spy.first().first().toString(), _localRoot.filePath(virtualFilePath));
        QVERIFY(openedUrls.isEmpty());
    }

    void testRunFallsBackToBrowser_data()
    {
        QTest::addColumn<QString>("matchId");
        QTest::addColumn<QString>("actionId");

        QTest::newRow("not synced") << matchIdFor(u"/Docs/remote-only.pdf"_s) << QString();
        QTest::newRow("open in browser") << matchIdFor(u"/Docs/report.pdf"_s) << QString(KRunnerFileMatcher::openInBrowserActionId);
        QTest::newRow("unknown account") << matchIdFor(u"/Docs/report.pdf"_s, u"99"_s) << QString();
        QTest::newRow("no server path") << matchIdFor({}) << QString();
    }

    void testRunFallsBackToBrowser()
    {
        QFETCH(QString, matchId);
        QFETCH(QString, actionId);
        _service->Run(matchId, actionId);
        QCOMPARE(openedUrls, QList<QUrl>{webUrl});
    }

    void testRunIgnoresInvalidInput()
    {
        _service->Run(u"not a match id"_s, {});
        _service->Run(matchIdFor(u"/Docs/report.pdf"_s), u"delete"_s);
        QVERIFY(openedUrls.isEmpty());
    }
};

QTEST_MAIN(TestKRunnerService)
#include "testkrunnerservice.moc"
