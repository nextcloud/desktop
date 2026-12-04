/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QClipboard>
#include <QGuiApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QtTest>

#include "account.h"
#include "accountstate.h"
#include "common/syncjournalfilerecord.h"
#include "configfile.h"
#include "folder.h"
#include "folderman.h"
#include "macOS/shareextensioninbox.h"
#include "macOS/shareextensionrequest.h"

#include "foldermantestutils.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

using namespace OCC;
using namespace OCC::Mac;
using namespace Qt::StringLiterals;

namespace
{

constexpr auto sharedLink = "https://cloud.example.com/s/Xy7pQ2";

QByteArray manifest(const QString &target, const QStringList &files, bool copyLink = false, int version = ShareExtensionRequest::formatVersion)
{
    return QJsonDocument(QJsonObject{
                             {u"version"_s, version},
                             {u"target"_s, target},
                             {u"copyLink"_s, copyLink},
                             {u"files"_s, QJsonArray::fromStringList(files)},
                         })
        .toJson();
}

bool writeFile(const QString &path, const QByteArray &content)
{
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(content) == content.size();
}

QByteArray readFile(const QString &path)
{
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? file.readAll() : QByteArray();
}

/// Writes a request directory with @p manifestData and the files in @p files (name → content).
bool writeRequest(const QString &requestDirectory, const QByteArray &manifestData, const QMap<QString, QByteArray> &files)
{
    const QDir directory(requestDirectory);
    if (!directory.mkpath(QString::fromLatin1(ShareExtensionRequest::filesDirectoryName))) {
        return false;
    }
    for (auto it = files.cbegin(); it != files.cend(); ++it) {
        if (!writeFile(directory.filePath(u"%1/%2"_s.arg(QString::fromLatin1(ShareExtensionRequest::filesDirectoryName), it.key())), it.value())) {
            return false;
        }
    }
    return manifestData.isNull() || writeFile(directory.filePath(QString::fromLatin1(ShareExtensionRequest::manifestFileName)), manifestData);
}

}

class TestShareExtensionInbox : public QObject
{
    Q_OBJECT

    FolderManTestHelper _folderManHelper;
    std::unique_ptr<QTemporaryDir> _confDir;
    std::unique_ptr<QTemporaryDir> _syncDir;
    std::unique_ptr<QTemporaryDir> _inboxDir;
    std::unique_ptr<FakeQNAM> _fakeQnam;
    AccountPtr _account;
    AccountStatePtr _accountState;
    Folder *_folder = nullptr;
    QList<QByteArray> _shareRequestBodies;
    bool _shareRequestsFail = false;

    [[nodiscard]] QString requestPath(const QString &id) const
    {
        return QDir(_inboxDir->path()).filePath(u"%1/%2"_s.arg(QString::fromLatin1(ShareExtensionInbox::requestsDirectoryName), id));
    }

    [[nodiscard]] QString syncedPath(const QString &name) const
    {
        return QDir(_folder->path()).filePath(name);
    }

    void markUploaded(const QString &name)
    {
        SyncJournalFileRecord record;
        record._path = name.toUtf8();
        record._type = ItemTypeFile;
        record._etag = "etag";
        record._fileId = "fileid";
        record._modtime = QDateTime::currentSecsSinceEpoch();
        QVERIFY(_folder->journalDb()->setFileRecord(record));
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        qRegisterMetaType<OCC::SyncResult>("OCC::SyncResult");
    }

    void init()
    {
        _confDir = std::make_unique<QTemporaryDir>();
        ConfigFile::setConfDir(_confDir->path());
        _syncDir = std::make_unique<QTemporaryDir>();
        _inboxDir = std::make_unique<QTemporaryDir>();
        _shareRequestBodies.clear();
        _shareRequestsFail = false;

        _fakeQnam = std::make_unique<FakeQNAM>(FileInfo{});
        _fakeQnam->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *device) -> QNetworkReply * {
            if (op != QNetworkAccessManager::PostOperation || !request.url().path().endsWith("apps/files_sharing/api/v1/shares"_L1)) {
                return nullptr;
            }
            device->open(QIODevice::ReadOnly);
            _shareRequestBodies.append(device->readAll());
            if (_shareRequestsFail) {
                return new FakeErrorReply(op, request, this, 404, R"({"ocs":{"meta":{"status":"failure","statuscode":404,"message":"Wrong path"},"data":[]}})");
            }
            const QJsonObject data{{u"id"_s, u"7"_s}, {u"share_type"_s, 3}, {u"url"_s, QString::fromLatin1(sharedLink)}, {u"token"_s, u"Xy7pQ2"_s}};
            const QJsonObject reply{{u"ocs"_s, QJsonObject{{u"meta"_s, QJsonObject{{u"statuscode"_s, 200}}}, {u"data"_s, data}}}};
            return new FakePayloadReply(op, request, QJsonDocument(reply).toJson(), this);
        });

        _account = Account::create();
        _account->setCredentials(new FakeCredentials{_fakeQnam.get()});
        _account->setUrl(QUrl(u"http://cloud.example.com"_s));
        _accountState = AccountStatePtr{new FakeAccountState{_account}};

        auto definition = folderDefinition(_syncDir->path());
        definition.targetPath = u"/Uploads"_s;
        definition.paused = true;
        _folder = FolderMan::instance()->addFolder(_accountState.data(), definition);
        QVERIFY(_folder);
    }

    void cleanup()
    {
        FolderMan::instance()->unloadAndDeleteAllFolders();
        _folder = nullptr;
        _accountState.reset();
        _account.reset();
    }

    void testRequestValidation_data()
    {
        QTest::addColumn<QByteArray>("manifestData");
        QTest::addColumn<QStringList>("presentFiles");
        QTest::addColumn<bool>("valid");

        const QStringList report{u"report.pdf"_s};
        QTest::newRow("valid") << manifest(u"0"_s, report, true) << report << true;
        QTest::newRow("missing manifest") << QByteArray() << report << false;
        QTest::newRow("malformed manifest") << QByteArray("{\"version\": 1,") << report << false;
        QTest::newRow("unsupported version") << manifest(u"0"_s, report, false, ShareExtensionRequest::formatVersion + 1) << report << false;
        QTest::newRow("no target") << manifest(QString(), report) << report << false;
        QTest::newRow("no files") << manifest(u"0"_s, {}) << report << false;
        QTest::newRow("missing file") << manifest(u"0"_s, {u"report.pdf"_s, u"photo.jpg"_s}) << report << false;
        QTest::newRow("parent directory") << manifest(u"0"_s, {u"../report.pdf"_s}) << report << false;
        QTest::newRow("dot dot") << manifest(u"0"_s, {u".."_s}) << report << false;
        QTest::newRow("subdirectory") << manifest(u"0"_s, {u"sub/report.pdf"_s}) << report << false;
        QTest::newRow("duplicate") << manifest(u"0"_s, {u"report.pdf"_s, u"report.pdf"_s}) << report << false;
    }

    void testRequestValidation()
    {
        QFETCH(QByteArray, manifestData);
        QFETCH(QStringList, presentFiles);
        QFETCH(bool, valid);

        QMap<QString, QByteArray> files;
        for (const auto &name : std::as_const(presentFiles)) {
            files.insert(name, "content");
        }
        const auto directory = requestPath(u"request"_s);
        QVERIFY(writeRequest(directory, manifestData, files));

        QString error;
        const auto request = ShareExtensionRequest::fromDirectory(directory, &error);
        QCOMPARE(request.has_value(), valid);
        QCOMPARE(error.isEmpty(), valid);
        if (valid) {
            QCOMPARE(request->targetFolderAlias, u"0"_s);
            QCOMPARE(request->fileNames, presentFiles);
            QVERIFY(request->copyLink);
        }
    }

    void testRequestRejectsSymbolicLinks()
    {
        const auto directory = requestPath(u"request"_s);
        QVERIFY(writeRequest(directory, manifest(u"0"_s, {u"secret"_s}), {}));
        QVERIFY(writeFile(QDir(_syncDir->path()).filePath(u"secret.txt"_s), "secret"));
        QVERIFY(QFile::link(QDir(_syncDir->path()).filePath(u"secret.txt"_s), QDir(directory).filePath(u"files/secret"_s)));

        QString error;
        QVERIFY(!ShareExtensionRequest::fromDirectory(directory, &error));
        QVERIFY(error.contains(u"secret"_s));
    }

    void testWriteTargets()
    {
        ShareExtensionInbox inbox(_inboxDir->path());
        inbox.start();

        const auto readTargets = [this] {
            return QJsonDocument::fromJson(readFile(QDir(_inboxDir->path()).filePath(QString::fromLatin1(ShareExtensionInbox::targetsFileName)))).object();
        };

        auto document = readTargets();
        QCOMPARE(document.value("version"_L1).toInt(), ShareExtensionInbox::targetsFormatVersion);
        auto targets = document.value("targets"_L1).toArray();
        QCOMPARE(targets.size(), 1);
        const auto target = targets.first().toObject();
        QCOMPARE(target.value("id"_L1).toString(), _folder->alias());
        QCOMPARE(target.value("account"_L1).toString(), _account->displayName());
        QCOMPARE(target.value("folder"_L1).toString(), _folder->shortGuiLocalPath());
        QCOMPARE(target.value("remotePath"_L1).toString(), u"/Uploads"_s);
        QCOMPARE(target.value("canCreateLink"_L1).toBool(), true);

        _account->setCapabilities(QVariantMap{
            {u"files_sharing"_s,
             QVariantMap{
                 {u"api_enabled"_s, true},
                 {u"public"_s, QVariantMap{{u"enabled"_s, true}, {u"password"_s, QVariantMap{{u"enforced"_s, true}}}}},
             }},
        });
        inbox.writeTargets();
        QCOMPARE(readTargets().value("targets"_L1).toArray().first().toObject().value("canCreateLink"_L1).toBool(), false);

        FolderMan::instance()->unloadAndDeleteAllFolders();
        _folder = nullptr;
        QVERIFY(readTargets().value("targets"_L1).toArray().isEmpty());
    }

    void testFilesAreMovedIntoTheSyncFolder()
    {
        QVERIFY(writeFile(syncedPath(u"report.pdf"_s), "existing"));
        QVERIFY(writeRequest(requestPath(u"request"_s),
                             manifest(_folder->alias(), {u"report.pdf"_s, u"notes"_s}),
                             {{u"report.pdf"_s, "shared report"}, {u"notes"_s, "shared notes"}}));

        ShareExtensionInbox inbox(_inboxDir->path());
        QSignalSpy notifications(&inbox, &ShareExtensionInbox::notificationRequested);
        inbox.processRequests();

        QCOMPARE(readFile(syncedPath(u"report.pdf"_s)), QByteArray("existing"));
        QCOMPARE(readFile(syncedPath(u"report (2).pdf"_s)), QByteArray("shared report"));
        QCOMPARE(readFile(syncedPath(u"notes"_s)), QByteArray("shared notes"));
        QVERIFY(!QFileInfo::exists(requestPath(u"request"_s)));

        QCOMPARE(notifications.size(), 1);
        QVERIFY(notifications.first().at(1).toString().contains(_folder->shortGuiLocalPath()));
        QVERIFY(_shareRequestBodies.isEmpty());
    }

    void testRequestForUnknownFolderIsDiscarded()
    {
        QVERIFY(writeRequest(requestPath(u"request"_s), manifest(u"unknown"_s, {u"report.pdf"_s}), {{u"report.pdf"_s, "shared report"}}));

        ShareExtensionInbox inbox(_inboxDir->path());
        QSignalSpy notifications(&inbox, &ShareExtensionInbox::notificationRequested);
        inbox.processRequests();

        QVERIFY(!QFileInfo::exists(requestPath(u"request"_s)));
        QVERIFY(!QFileInfo::exists(syncedPath(u"report.pdf"_s)));
        QCOMPARE(notifications.size(), 1);
    }

    void testInvalidRequestIsDiscarded()
    {
        QVERIFY(writeRequest(requestPath(u"request"_s), manifest(_folder->alias(), {u"../report.pdf"_s}), {{u"report.pdf"_s, "shared report"}}));

        ShareExtensionInbox inbox(_inboxDir->path());
        QSignalSpy notifications(&inbox, &ShareExtensionInbox::notificationRequested);
        inbox.processRequests();

        QVERIFY(!QFileInfo::exists(requestPath(u"request"_s)));
        QVERIFY(!QFileInfo::exists(syncedPath(u"report.pdf"_s)));
        QCOMPARE(notifications.size(), 1);
    }

    void testQueuedAndNewRequestsArePickedUp()
    {
        QVERIFY(writeRequest(requestPath(u"queued"_s), manifest(_folder->alias(), {u"queued.txt"_s}), {{u"queued.txt"_s, "queued"}}));

        ShareExtensionInbox inbox(_inboxDir->path());
        inbox.start();
        QCOMPARE(readFile(syncedPath(u"queued.txt"_s)), QByteArray("queued"));

        // The extension assembles a request outside the requests directory and moves it in once complete.
        const auto staged = QDir(_inboxDir->path()).filePath(u"Staging/new"_s);
        QVERIFY(writeRequest(staged, manifest(_folder->alias(), {u"new.txt"_s}), {{u"new.txt"_s, "new"}}));
        QVERIFY(QDir().rename(staged, requestPath(u"new"_s)));

        QTRY_COMPARE(readFile(syncedPath(u"new.txt"_s)), QByteArray("new"));
        QVERIFY(!QFileInfo::exists(requestPath(u"new"_s)));
    }

    void testLinkIsCreatedOnceUploaded()
    {
        QVERIFY(writeRequest(requestPath(u"request"_s), manifest(_folder->alias(), {u"report.pdf"_s}, true), {{u"report.pdf"_s, "shared report"}}));
        QGuiApplication::clipboard()->clear();

        ShareExtensionInbox inbox(_inboxDir->path());
        QSignalSpy notifications(&inbox, &ShareExtensionInbox::notificationRequested);
        inbox.processRequests();
        QVERIFY(QFileInfo::exists(syncedPath(u"report.pdf"_s)));
        QCOMPARE(notifications.size(), 0);

        Q_EMIT _folder->syncFinished(SyncResult{});
        QCOMPARE(_shareRequestBodies.size(), 0);

        markUploaded(u"report.pdf"_s);
        Q_EMIT _folder->syncFinished(SyncResult{});

        QTRY_COMPARE(notifications.size(), 1);
        QCOMPARE(_shareRequestBodies.size(), 1);
        const QUrlQuery body(QString::fromUtf8(_shareRequestBodies.first()));
        QCOMPARE(body.queryItemValue(u"path"_s, QUrl::FullyDecoded), u"/Uploads/report.pdf"_s);
        QCOMPARE(body.queryItemValue(u"shareType"_s), u"3"_s);
        QCOMPARE(QGuiApplication::clipboard()->text(), QString::fromLatin1(sharedLink));

        Q_EMIT _folder->syncFinished(SyncResult{});
        QCOMPARE(_shareRequestBodies.size(), 1);
    }

    void testNoLinkWhenNeverUploaded()
    {
        QVERIFY(writeRequest(requestPath(u"request"_s), manifest(_folder->alias(), {u"report.pdf"_s}, true), {{u"report.pdf"_s, "shared report"}}));

        ShareExtensionInbox inbox(_inboxDir->path());
        QSignalSpy notifications(&inbox, &ShareExtensionInbox::notificationRequested);
        inbox.processRequests();

        for (auto sync = 1; sync < ShareExtensionInbox::maxSyncsBeforeLinkCreation; ++sync) {
            Q_EMIT _folder->syncFinished(SyncResult{});
        }
        QCOMPARE(notifications.size(), 0);

        Q_EMIT _folder->syncFinished(SyncResult{});
        QCOMPARE(notifications.size(), 1);
        QVERIFY(notifications.first().at(1).toString().contains(u"report.pdf"_s));

        markUploaded(u"report.pdf"_s);
        Q_EMIT _folder->syncFinished(SyncResult{});
        QCOMPARE(_shareRequestBodies.size(), 0);
    }

    void testLinkCreationErrorIsReported()
    {
        QVERIFY(writeRequest(requestPath(u"request"_s), manifest(_folder->alias(), {u"report.pdf"_s}, true), {{u"report.pdf"_s, "shared report"}}));
        _shareRequestsFail = true;
        QGuiApplication::clipboard()->clear();

        ShareExtensionInbox inbox(_inboxDir->path());
        QSignalSpy notifications(&inbox, &ShareExtensionInbox::notificationRequested);
        inbox.processRequests();
        markUploaded(u"report.pdf"_s);
        Q_EMIT _folder->syncFinished(SyncResult{});

        QTRY_COMPARE(notifications.size(), 1);
        QVERIFY(notifications.first().at(1).toString().contains(u"Wrong path"_s));
        QVERIFY(QGuiApplication::clipboard()->text().isEmpty());
    }
};

QTEST_MAIN(TestShareExtensionInbox)
#include "testshareextensioninbox.moc"
