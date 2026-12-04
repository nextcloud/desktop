/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/krunner/krunnerfilematcher.h"
#include "gui/krunner/krunnerfilesearchjob.h"

#include "account.h"
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "theme.h"

#include <QDir>
#include <QJsonArray>
#include <QPointer>
#include <QSignalSpy>
#include <QTest>
#include <QUrlQuery>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

constexpr auto filesSearchPath = "/ocs/v2.php/search/providers/files/search"_L1;
constexpr auto signalTimeoutMs = 5000;

QJsonObject entry(const QString &title, const QString &resourceUrl, const QString &path = {}, const QString &icon = u"icon-pdf"_s, const QString &subline = {})
{
    QJsonObject result{
        {u"title"_s, title},
        {u"resourceUrl"_s, resourceUrl},
        {u"icon"_s, icon},
        {u"subline"_s, subline},
        {u"thumbnailUrl"_s, QString()},
    };
    if (!path.isEmpty()) {
        result.insert(u"attributes"_s, QJsonObject{{u"fileId"_s, u"1"_s}, {u"path"_s, path}});
    }
    return result;
}

QJsonDocument searchReply(const QJsonArray &entries)
{
    return QJsonDocument(QJsonObject{
        {u"ocs"_s,
         QJsonObject{
             {u"meta"_s, QJsonObject{{u"status"_s, u"ok"_s}, {u"statuscode"_s, 200}, {u"message"_s, u"OK"_s}}},
             {u"data"_s, QJsonObject{{u"name"_s, u"Files"_s}, {u"isPaginated"_s, true}, {u"entries"_s, entries}, {u"cursor"_s, 10}}},
         }},
    });
}

struct FakeServer {
    FakeServer(const QString &url, const QString &accountId)
        : qnam(new FakeQNAM({}))
    {
        account = Account::create();
        account->setProperty("id", accountId);
        account->setCredentials(new FakeCredentials{qnam.data()});
        account->setUrl(QUrl(url));
        fakeAccountState = new FakeAccountState(account);
        accountState = AccountStatePtr(fakeAccountState);
    }

    QScopedPointer<FakeQNAM> qnam;
    AccountPtr account;
    FakeAccountState *fakeAccountState = nullptr;
    AccountStatePtr accountState;
    QList<QUrl> requests;
};

void serveSearchReply(FakeServer &server, const QJsonDocument &reply, int delayMs = 0)
{
    server.qnam->setOverride([&server, reply, delayMs](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
        server.requests.append(request.url());
        if (request.url().path() != filesSearchPath) {
            return new FakeErrorReply(op, request, server.qnam.data(), 404);
        }
        return new FakePayloadReply(op, request, reply.toJson(QJsonDocument::Compact), delayMs, server.qnam.data());
    });
}

void runSearch(const QList<AccountStatePtr> &accounts, const QString &query, std::chrono::milliseconds timeout, QList<KRunnerMatch> &result, int &finishedCount)
{
    finishedCount = 0;
    QPointer<KRunnerFileSearchJob> job = new KRunnerFileSearchJob(accounts, query, timeout);
    QObject::connect(job, &KRunnerFileSearchJob::finished, [&result, &finishedCount](const QList<KRunnerMatch> &matches) {
        result = matches;
        ++finishedCount;
    });
    job->start();
    QTRY_VERIFY_WITH_TIMEOUT(finishedCount > 0, signalTimeoutMs);
    QTRY_VERIFY_WITH_TIMEOUT(job.isNull(), signalTimeoutMs);
}

QList<KRunnerMatch> search(const QList<AccountStatePtr> &accounts, const QString &query)
{
    QList<KRunnerMatch> result;
    auto finishedCount = 0;
    runSearch(accounts, query, KRunnerFileSearchJob::defaultTimeout, result, finishedCount);
    return result;
}

}

class TestKRunnerFileSearch : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
    }

    void testIsSearchableQuery_data()
    {
        QTest::addColumn<QString>("query");
        QTest::addColumn<bool>("searchable");

        QTest::newRow("empty") << QString() << false;
        QTest::newRow("too short") << u"ab"_s << false;
        QTest::newRow("short with spaces") << u"  ab  "_s << false;
        QTest::newRow("minimum length") << u"abc"_s << true;
        QTest::newRow("minimum length with spaces") << u" abc "_s << true;
    }

    void testIsSearchableQuery()
    {
        QFETCH(QString, query);
        QFETCH(bool, searchable);
        QCOMPARE(KRunnerFileMatcher::isSearchableQuery(query), searchable);
    }

    void testServerPathForEntry_data()
    {
        QTest::addColumn<QJsonObject>("searchEntry");
        QTest::addColumn<QString>("expectedPath");

        QTest::newRow("path attribute") << entry(u"a.pdf"_s, u"https://cloud.example/index.php/f/1"_s, u"/Docs/a.pdf"_s) << u"/Docs/a.pdf"_s;
        QTest::newRow("path attribute without leading slash")
            << entry(u"a.pdf"_s, u"https://cloud.example/index.php/f/1"_s, u"Docs/a.pdf"_s) << u"/Docs/a.pdf"_s;
        QTest::newRow("resource url fallback") << entry(u"a b.pdf"_s, u"/index.php/apps/files/?dir=/Docs/Sub&scrollto=a%20b.pdf"_s) << u"/Docs/Sub/a b.pdf"_s;
        QTest::newRow("resource url fallback in root") << entry(u"a.pdf"_s, u"/index.php/apps/files/?dir=/&scrollto=a.pdf"_s) << u"/a.pdf"_s;
        QTest::newRow("no path information") << entry(u"a.pdf"_s, u"https://cloud.example/index.php/f/1"_s) << QString();
        QTest::newRow("resource url without file name") << entry(u"Docs"_s, u"/index.php/apps/files/?dir=/Docs"_s) << QString();
    }

    void testServerPathForEntry()
    {
        QFETCH(QJsonObject, searchEntry);
        QFETCH(QString, expectedPath);
        QCOMPARE(KRunnerFileMatcher::serverPathForEntry(searchEntry), expectedPath);
    }

    void testRelevanceTiers()
    {
        const auto query = u"report"_s;
        const auto exact = KRunnerFileMatcher::relevance(u"Report"_s, query, 0);
        const auto exactBaseName = KRunnerFileMatcher::relevance(u"report.pdf"_s, query, 0);
        const auto prefix = KRunnerFileMatcher::relevance(u"report-2026.pdf"_s, query, 0);
        const auto substring = KRunnerFileMatcher::relevance(u"annual report.pdf"_s, query, 0);
        const auto other = KRunnerFileMatcher::relevance(u"summary.pdf"_s, query, 0);

        QCOMPARE(exact, exactBaseName);
        QVERIFY(exact > prefix);
        QVERIFY(prefix > substring);
        QVERIFY(substring > other);
        QVERIFY(other > 0);
        QVERIFY(exact <= 1);

        QCOMPARE(KRunnerFileMatcher::categoryRelevance(u"REPORT.pdf"_s, query), KRunnerFileMatcher::exactCategoryRelevance);
        QCOMPARE(KRunnerFileMatcher::categoryRelevance(u"report-2026.pdf"_s, query), KRunnerFileMatcher::partialCategoryRelevance);
    }

    void testRelevanceServerRank()
    {
        const auto query = u"report"_s;
        QVERIFY(KRunnerFileMatcher::relevance(u"report-a.pdf"_s, query, 0) > KRunnerFileMatcher::relevance(u"report-b.pdf"_s, query, 1));
        // A late prefix match still beats an early substring match.
        QVERIFY(KRunnerFileMatcher::relevance(u"report-a.pdf"_s, query, 10000) > KRunnerFileMatcher::relevance(u"my report.pdf"_s, query, 0));
        QCOMPARE(KRunnerFileMatcher::relevance(u"report-a.pdf"_s, query, -5), KRunnerFileMatcher::relevance(u"report-a.pdf"_s, query, 0));
    }

    void testIconName()
    {
        QCOMPARE(KRunnerFileMatcher::iconName(u"Docs"_s, true), u"folder"_s);
        QCOMPARE(KRunnerFileMatcher::iconName(u"a.pdf"_s, false), u"application-pdf"_s);
        QCOMPARE(KRunnerFileMatcher::iconName(u"no-extension"_s, false), u"application-octet-stream"_s);
    }

    void testMatchIdRoundTrip()
    {
        const auto target = KRunnerFileMatcher::Target{
            .accountId = u"1"_s,
            .serverPath = u"/Ordner: 100% & mehr/Bericht ü.pdf"_s,
            .webUrl = QUrl(u"https://cloud.example/index.php/f/42?x=a:b"_s),
        };
        const auto id = KRunnerFileMatcher::matchId(target);
        const auto decoded = KRunnerFileMatcher::targetFromMatchId(id);
        QVERIFY(decoded);
        QCOMPARE(decoded->accountId, target.accountId);
        QCOMPARE(decoded->serverPath, target.serverPath);
        QCOMPARE(decoded->webUrl, target.webUrl);

        const auto withoutPath =
            KRunnerFileMatcher::targetFromMatchId(KRunnerFileMatcher::matchId({.accountId = u"2"_s, .serverPath = {}, .webUrl = target.webUrl}));
        QVERIFY(withoutPath);
        QVERIFY(withoutPath->serverPath.isEmpty());
    }

    void testInvalidMatchId_data()
    {
        QTest::addColumn<QString>("matchId");

        QTest::newRow("empty") << QString();
        QTest::newRow("too few fields") << u"1:%2Fa.pdf"_s;
        QTest::newRow("too many fields") << u"1:%2Fa.pdf:https%3A%2F%2Fcloud.example:extra"_s;
        QTest::newRow("empty account") << u":%2Fa.pdf:https%3A%2F%2Fcloud.example"_s;
        QTest::newRow("relative url") << u"1:%2Fa.pdf:%2Findex.php%2Ff%2F1"_s;
    }

    void testInvalidMatchId()
    {
        QFETCH(QString, matchId);
        QVERIFY(!KRunnerFileMatcher::targetFromMatchId(matchId));
    }

    void testUrlToOpen_data()
    {
        QTest::addColumn<QString>("actionId");
        QTest::addColumn<QStringList>("localFiles");
        QTest::addColumn<QUrl>("expectedUrl");

        const auto webUrl = QUrl(u"https://cloud.example/index.php/f/1"_s);
        // The root path includes the drive on Windows, which keeps these paths absolute on every platform.
        const auto root = QDir::rootPath();
        const auto localFiles = QStringList{root + u"home/user/Nextcloud/Docs/a.pdf"_s, root + u"home/user/Other/Docs/a.pdf"_s};
        const auto openFolder = QString(KRunnerFileMatcher::openContainingFolderActionId);
        const auto openInBrowser = QString(KRunnerFileMatcher::openInBrowserActionId);

        QTest::newRow("default, local copy") << QString() << localFiles << QUrl::fromLocalFile(localFiles.first());
        QTest::newRow("default, no local copy") << QString() << QStringList() << webUrl;
        QTest::newRow("folder, local copy") << openFolder << localFiles << QUrl::fromLocalFile(root + u"home/user/Nextcloud/Docs"_s);
        QTest::newRow("folder, no local copy") << openFolder << QStringList() << webUrl;
        QTest::newRow("browser, local copy") << openInBrowser << localFiles << webUrl;
        QTest::newRow("unknown action") << u"delete"_s << localFiles << QUrl();
    }

    void testUrlToOpen()
    {
        QFETCH(QString, actionId);
        QFETCH(QStringList, localFiles);
        QFETCH(QUrl, expectedUrl);
        QCOMPARE(KRunnerFileMatcher::urlToOpen(actionId, localFiles, QUrl(u"https://cloud.example/index.php/f/1"_s)), expectedUrl);
    }

    void testMatchesFromSearchReply()
    {
        const auto reply = searchReply({
            entry(u"annual report.pdf"_s, u"https://cloud.example/index.php/f/7"_s, u"/Docs/annual report.pdf"_s, u"icon-pdf"_s, u"in Docs"_s),
            entry(u"Report"_s, u"/index.php/apps/files/?dir=/&scrollto=Report"_s, {}, u"icon-folder"_s),
            entry({}, u"https://cloud.example/index.php/f/9"_s, u"/untitled"_s),
            entry(u"no url.pdf"_s, {}, u"/no url.pdf"_s),
        });

        const auto matches = KRunnerFileMatcher::matchesFromSearchReply(reply, u" report "_s, u"3"_s, QUrl(u"https://cloud.example"_s), u"Nextcloud"_s);
        QCOMPARE(matches.size(), 2);

        const auto &file = matches.at(0);
        QCOMPARE(file.text, u"annual report.pdf"_s);
        QCOMPARE(file.iconName, u"application-pdf"_s);
        QCOMPARE(file.categoryRelevance, KRunnerFileMatcher::partialCategoryRelevance);
        QCOMPARE(file.relevance, KRunnerFileMatcher::relevance(file.text, u"report"_s, 0));
        QCOMPARE(file.properties.value(u"subtext"_s).toString(), u"in Docs"_s);
        QCOMPARE(file.properties.value(u"category"_s).toString(), u"Nextcloud"_s);
        QCOMPARE(file.properties.value(u"urls"_s).toStringList(), QStringList{u"https://cloud.example/index.php/f/7"_s});
        const auto fileTarget = KRunnerFileMatcher::targetFromMatchId(file.id);
        QVERIFY(fileTarget);
        QCOMPARE(fileTarget->accountId, u"3"_s);
        QCOMPARE(fileTarget->serverPath, u"/Docs/annual report.pdf"_s);

        const auto &folder = matches.at(1);
        QCOMPARE(folder.iconName, u"folder"_s);
        QCOMPARE(folder.categoryRelevance, KRunnerFileMatcher::exactCategoryRelevance);
        QVERIFY(!folder.properties.contains(u"subtext"_s));
        const auto folderTarget = KRunnerFileMatcher::targetFromMatchId(folder.id);
        QVERIFY(folderTarget);
        QCOMPARE(folderTarget->serverPath, u"/Report"_s);
        QCOMPARE(folderTarget->webUrl, QUrl(u"https://cloud.example/index.php/apps/files/?dir=/&scrollto=Report"_s));
    }

    void testMatchesFromInvalidReply()
    {
        QVERIFY(KRunnerFileMatcher::matchesFromSearchReply({}, u"report"_s, u"1"_s, QUrl(u"https://cloud.example"_s), {}).isEmpty());
        const auto noEntries = QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, QJsonObject{}}}}});
        QVERIFY(KRunnerFileMatcher::matchesFromSearchReply(noEntries, u"report"_s, u"1"_s, QUrl(u"https://cloud.example"_s), {}).isEmpty());
    }

    void testSearchJobRequestsAndRanks()
    {
        FakeServer server(u"https://cloud.example"_s, u"0"_s);
        serveSearchReply(server,
                         searchReply({
                             entry(u"my report.pdf"_s, u"https://cloud.example/index.php/f/1"_s, u"/my report.pdf"_s),
                             entry(u"report.pdf"_s, u"https://cloud.example/index.php/f/2"_s, u"/report.pdf"_s),
                         }));

        const auto matches = search({server.accountState}, u"  report "_s);
        QVERIFY(!QTest::currentTestFailed());

        QCOMPARE(server.requests.size(), 1);
        const auto request = server.requests.first();
        QCOMPARE(request.path(), filesSearchPath);
        const QUrlQuery requestQuery(request);
        QCOMPARE(requestQuery.queryItemValue(u"term"_s), u"report"_s);
        QCOMPARE(requestQuery.queryItemValue(u"limit"_s), QString::number(KRunnerFileSearchJob::resultsPerAccount));
        QCOMPARE(requestQuery.queryItemValue(u"format"_s), u"json"_s);

        QCOMPARE(matches.size(), 2);
        QCOMPARE(matches.at(0).text, u"report.pdf"_s);
        QCOMPARE(matches.at(1).text, u"my report.pdf"_s);
        QCOMPARE(matches.at(0).properties.value(u"category"_s).toString(), Theme::instance()->appNameGUI());
        const auto target = KRunnerFileMatcher::targetFromMatchId(matches.at(0).id);
        QVERIFY(target);
        QCOMPARE(target->accountId, u"0"_s);
    }

    void testSearchJobSkipsFailedAndDisconnectedAccounts()
    {
        FakeServer working(u"https://one.example"_s, u"1"_s);
        serveSearchReply(working, searchReply({entry(u"report.pdf"_s, u"https://one.example/index.php/f/2"_s, u"/report.pdf"_s)}));

        FakeServer failing(u"https://two.example"_s, u"2"_s);
        failing.qnam->setOverride([&failing](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            failing.requests.append(request.url());
            return new FakeErrorReply(op, request, failing.qnam.data(), 500);
        });

        FakeServer disconnected(u"https://three.example"_s, u"3"_s);
        serveSearchReply(disconnected, searchReply({entry(u"report.pdf"_s, u"https://three.example/index.php/f/2"_s, u"/report.pdf"_s)}));
        disconnected.fakeAccountState->setStateForTesting(AccountState::Disconnected);

        const auto matches = search({working.accountState, failing.accountState, disconnected.accountState}, u"report"_s);
        QVERIFY(!QTest::currentTestFailed());

        QCOMPARE(working.requests.size(), 1);
        QCOMPARE(failing.requests.size(), 1);
        QVERIFY(disconnected.requests.isEmpty());
        QCOMPARE(matches.size(), 1);
        QCOMPARE(matches.first().properties.value(u"category"_s).toString(), working.account->displayName());
        const auto target = KRunnerFileMatcher::targetFromMatchId(matches.first().id);
        QVERIFY(target);
        QCOMPARE(target->accountId, u"1"_s);
    }

    void testSearchJobWithoutRequest()
    {
        FakeServer server(u"https://cloud.example"_s, u"0"_s);
        serveSearchReply(server, searchReply({entry(u"ab.pdf"_s, u"https://cloud.example/index.php/f/1"_s, u"/ab.pdf"_s)}));

        QVERIFY(search({server.accountState}, u"ab"_s).isEmpty());
        QVERIFY(search({}, u"report"_s).isEmpty());
        QVERIFY(!QTest::currentTestFailed());
        QVERIFY(server.requests.isEmpty());
    }

    void testSearchJobTimeout()
    {
        FakeServer server(u"https://cloud.example"_s, u"0"_s);
        constexpr auto slowReplyMs = 2000;
        serveSearchReply(server, searchReply({entry(u"report.pdf"_s, u"https://cloud.example/index.php/f/1"_s, u"/report.pdf"_s)}), slowReplyMs);

        QList<KRunnerMatch> matches;
        auto finishedCount = 0;
        runSearch({server.accountState}, u"report"_s, std::chrono::milliseconds(50), matches, finishedCount);
        QVERIFY(!QTest::currentTestFailed());

        QCOMPARE(server.requests.size(), 1);
        QVERIFY(matches.isEmpty());
        QCOMPARE(finishedCount, 1);
    }
};

QTEST_GUILESS_MAIN(TestKRunnerFileSearch)
#include "testkrunnerfilesearch.moc"
