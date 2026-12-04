/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2016 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QDesktopServices>
#include <QScopeGuard>
#include <QTemporaryDir>
#include <QtTest>
#include <qglobal.h>

#include "QtTest/qtestcase.h"
#include "common/utility.h"
#include "folderman.h"
#include "account.h"
#include "accountstate.h"
#include <accountmanager.h>
#include "configfile.h"
#include "socketapi/socketapi.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

#ifdef Q_OS_MACOS
#include "common/utility_mac_sandbox.h"
#endif

using namespace Qt::StringLiterals;
using namespace OCC;

static QByteArray fake400Response = R"(
{"ocs":{"meta":{"status":"failure","statuscode":400,"message":"Parameter is incorrect.\n"},"data":[]}}
)";

bool itemDidCompleteSuccessfully(const ItemCompletedSpy &spy, const QString &path)
{
    if (auto item = spy.findItem(path)) {
        return item->_status == SyncFileItem::Success;
    }
    return false;
}

class TestFolderMan: public QObject
{
    Q_OBJECT

    QPointer<FolderMan> _fm;
    QList<QUrl> _openedInternalLinks;

    Q_INVOKABLE void captureInternalLink(const QUrl &url)
    {
        _openedInternalLinks.append(url);
    }

    // Adds a sync folder for the fake server's root folder, so that a sync can run against it.
    Folder *addFolderSyncingRemoteRoot(FakeFolder &fakeFolder, const QString &localPath)
    {
        if (!QDir().mkpath(localPath)) {
            return nullptr;
        }
        auto definition = folderDefinition(localPath);
        definition.targetPath = u"/"_s;
        return _fm->addFolder(&fakeFolder.accountState(), definition);
    }

Q_SIGNALS:
    void incomingShareDeleted();

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    // Keeps tests off the device policy of the machine running them.
    void init()
    {
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });
    }

    void cleanup()
    {
        ConfigFile::setDeviceSourcesFactory({});
    }

    void internalLinkSocketAction()
    {
        QTemporaryDir configDir;
        QVERIFY(configDir.isValid());
        ConfigFile::setConfDir(configDir.path());
        FolderMan::resetInstance();
        _fm = FolderMan::instance();
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanupFolders = qScopeGuard([this] {
            _fm->unloadAndDeleteAllFolders();
        });
        const auto account = fakeFolder.account();
        account->setUrl(QUrl{u"https://example.com/nextcloud"_s});
        const auto folder = _fm->addFolder(&fakeFolder.accountState(), folderDefinition(fakeFolder.localPath()));
        QVERIFY(folder);
        folder->setSyncPaused(true);

        SyncJournalFileRecord record;
        record._path = "file.txt"_ba;
        record._fileId = "42oc123xyz987e"_ba;
        record._inode = 1;
        record._modtime = QDateTime::currentSecsSinceEpoch();
        record._type = ItemTypeFile;
        record._etag = "etag"_ba;
        QVERIFY(folder->journalDb()->setFileRecord(record));

        _openedInternalLinks.clear();
        QDesktopServices::setUrlHandler(u"https"_s, this, "captureInternalLink");
        const auto cleanupHandler = qScopeGuard([] {
            QDesktopServices::unsetUrlHandler(u"https"_s);
        });
        const auto openLink = [this](const QString &path) {
            auto *listener = static_cast<OCC::SocketListener *>(nullptr);
            return QMetaObject::invokeMethod(_fm->socketApi(),
                                             "command_OPEN_PRIVATE_LINK",
                                             Qt::DirectConnection,
                                             QGenericArgument("QString", &path),
                                             QGenericArgument("OCC::SocketListener*", &listener));
        };
        const auto localFile = fakeFolder.localPath() + u"file.txt"_s;
        account->setCapabilities({});
        QVERIFY(openLink(localFile));
        QCOMPARE(_openedInternalLinks, QList<QUrl>{QUrl{u"https://example.com/nextcloud/index.php/f/42"_s}});

        account->setCapabilities({{u"globalscale"_s, QVariantMap{{u"token"_s, u"abc123"_s}}}});
        QVERIFY(openLink(localFile));
        QCOMPARE(_openedInternalLinks.size(), 2);
        QCOMPARE(_openedInternalLinks.last(), QUrl{u"https://example.com/nextcloud/index.php/gf/abc123/42"_s});

        QVERIFY(openLink(configDir.path() + u"/outside.txt"_s));
        QVERIFY(openLink(fakeFolder.localPath() + u"missing.txt"_s));
        record._fileId.clear();
        QVERIFY(folder->journalDb()->setFileRecord(record));
        QVERIFY(openLink(localFile));
        QCOMPARE(_openedInternalLinks.size(), 2);
    }

    void testDeleteEncryptedFiles()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        QCOMPARE(fakeFolder.currentLocalState().children.count(), 4);

        ItemCompletedSpy completeSpy(fakeFolder);
        fakeFolder.localModifier().mkdir("encrypted");
        fakeFolder.localModifier().setE2EE("encrypted", true);
        fakeFolder.remoteModifier().mkdir("encrypted");
        fakeFolder.remoteModifier().setE2EE("encrypted", true);

        const auto fakeFileInfo = fakeFolder.remoteModifier().find("encrypted");
        QVERIFY(fakeFileInfo);
        QVERIFY(fakeFileInfo->isEncrypted);
        QCOMPARE(fakeFolder.currentLocalState().children.count(), 5);

        const auto fakeFileId = fakeFileInfo->fileId;
        const auto fakeQnam = new FakeQNAM({});
        // Let's avoid the null filename assert in the default FakeQNAM request creation
        const auto fakeQnamOverride = [this, fakeFileId](const QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *device) {
            Q_UNUSED(device)
            QNetworkReply *reply = nullptr;

            const auto reqUrl = req.url();
            const auto reqRawPath = reqUrl.path();
            const auto reqPath = reqRawPath.startsWith("/owncloud/") ? reqRawPath.mid(10) : reqRawPath;

            if (reqPath.startsWith(QStringLiteral("ocs/v2.php/apps/end_to_end_encryption/api/v1/meta-data/"))) {
                const auto splitUrlPath = reqPath.split('/');
                const auto fileId = splitUrlPath.last();

                const QUrlQuery urlQuery(req.url());
                const auto formatParam = urlQuery.queryItemValue(QStringLiteral("format"));

                if(fileId == fakeFileId && formatParam == QStringLiteral("json")) {
                    reply = new FakePayloadReply(op, req, QJsonDocument().toJson(), this);
                } else {
                    reply = new FakeErrorReply(op, req, this, 400, fake400Response);
                }
            }

            return reply;
        };
        fakeFolder.setServerOverride(fakeQnamOverride);
        fakeQnam->setOverride(fakeQnamOverride);

        const auto account = Account::create();
        const auto capabilities = QVariantMap {
            {QStringLiteral("end-to-end-encryption"), QVariantMap {
                {QStringLiteral("enabled"), true},
                {QStringLiteral("api-version"), QString::number(2.0)},
            }},
        };
        account->setCapabilities(capabilities);
        account->setCredentials(new FakeCredentials{fakeQnam});
        account->setUrl(QUrl(("owncloud://somehost/owncloud")));
        const auto accountState = new FakeAccountState(account);
        QVERIFY(accountState->isConnected());

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        auto folderDef = folderDefinition(fakeFolder.localPath());
        folderDef.targetPath = "";
        const auto folder = FolderMan::instance()->addFolder(accountState, folderDef);
        QVERIFY(folder);

        qRegisterMetaType<OCC::SyncResult>("SyncResult");
        QSignalSpy folderSyncDone(folder, &Folder::syncFinished);

        QDir dir(folder->path() + QStringLiteral("encrypted"));
        QVERIFY(dir.exists());
        QVERIFY(fakeFolder.remoteModifier().find("encrypted"));
        QVERIFY(fakeFolder.currentLocalState().find("encrypted"));
        QCOMPARE(fakeFolder.currentLocalState().children.count(), 5);

        // Rather than go through the pain of trying to replicate the E2EE response from
        // the server, let's just manually set the encryption bool in the folder journal
        SyncJournalFileRecord rec;
        QVERIFY(folder->journalDb()->getFileRecord(QStringLiteral("encrypted"), &rec));
        rec._modtime = QDateTime::currentSecsSinceEpoch();
        rec._e2eEncryptionStatus = SyncJournalFileRecord::EncryptionStatus::EncryptedMigratedV2_0;
        rec._path = QStringLiteral("encrypted").toUtf8();
        rec._type = CSyncEnums::ItemTypeDirectory;
        QVERIFY(folder->journalDb()->setFileRecord(rec));

        SyncJournalFileRecord updatedRec;
        QVERIFY(folder->journalDb()->getFileRecord(QStringLiteral("encrypted"), &updatedRec));
        QVERIFY(updatedRec.isE2eEncrypted());
        QVERIFY(updatedRec.isDirectory());

        FolderMan::instance()->removeE2eFiles(account);

        if (folderSyncDone.isEmpty()) {
            QVERIFY(folderSyncDone.wait());
        }

        QVERIFY(fakeFolder.currentRemoteState().find("encrypted"));
        QVERIFY(!fakeFolder.currentLocalState().find("encrypted"));
        QCOMPARE(fakeFolder.currentLocalState().children.count(), 4);
    }

    void testLeaveShare()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path()); // we don't want to pollute the user's config file

        constexpr auto firstSharePath = "A/sharedwithme_A.txt";
        constexpr auto secondSharePath = "A/B/sharedwithme_B.data";

        QScopedPointer<FakeQNAM> fakeQnam(new FakeQNAM({}));
        OCC::AccountPtr account = OCC::Account::create();
        account->setCredentials(new FakeCredentials{fakeQnam.data()});
        account->setUrl(QUrl(("http://example.de")));
        OCC::AccountManager::instance()->addAccount(account);

        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.remoteModifier().mkdir("A");

        fakeFolder.remoteModifier().insert(firstSharePath, 100);
        const auto firstShare = fakeFolder.remoteModifier().find(firstSharePath);
        QVERIFY(firstShare);
        firstShare->permissions.setPermission(OCC::RemotePermissions::CanRead);
        firstShare->permissions.setPermission(OCC::RemotePermissions::IsShared);

        fakeFolder.remoteModifier().mkdir("A/B");

        fakeFolder.remoteModifier().insert(secondSharePath, 100);
        const auto secondShare = fakeFolder.remoteModifier().find(secondSharePath);
        QVERIFY(secondShare);
        secondShare->permissions.setPermission(OCC::RemotePermissions::CanRead);
        secondShare->permissions.setPermission(OCC::RemotePermissions::IsShared);

        FolderMan *folderman = FolderMan::instance();
        QCOMPARE(folderman, _fm.get());
        OCC::AccountState *accountState = OCC::AccountManager::instance()->accounts().first().data();
        const auto folder = folderman->addFolder(accountState, folderDefinition(fakeFolder.localPath()));
        QVERIFY(folder);

        auto realFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(realFolder);

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        fakeQnam->setOverride([this, accountState, &fakeFolder](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *device) {
            Q_UNUSED(device);
            QNetworkReply *reply = nullptr;

            if (op != QNetworkAccessManager::DeleteOperation) {
                reply = new FakeErrorReply(op, req, this, 405);
                return reply;
            }

            if (req.url().path().isEmpty()) {
                reply = new FakeErrorReply(op, req, this, 404);
                return reply;
            }

            const auto filePathRelative = req.url().path().remove(accountState->account()->davPath());

            const auto foundFileInRemoteFolder = fakeFolder.remoteModifier().find(filePathRelative);

            if (filePathRelative.isEmpty() || !foundFileInRemoteFolder) {
                reply = new FakeErrorReply(op, req, this, 404);
                return reply;
            }

           fakeFolder.remoteModifier().remove(filePathRelative);
           reply = new FakePayloadReply(op, req, {}, nullptr);

           Q_EMIT incomingShareDeleted();

           return reply;
        });

        QSignalSpy incomingShareDeletedSignal(this, &TestFolderMan::incomingShareDeleted);

        // verify first share gets deleted
        folderman->leaveShare(fakeFolder.localPath() + firstSharePath);
        QCOMPARE(incomingShareDeletedSignal.count(), 1);
        QVERIFY(!fakeFolder.remoteModifier().find(firstSharePath));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // verify no share gets deleted
        folderman->leaveShare(fakeFolder.localPath() + "A/B/notsharedwithme_B.data");
        QCOMPARE(incomingShareDeletedSignal.count(), 1);
        QVERIFY(fakeFolder.remoteModifier().find("A/B/sharedwithme_B.data"));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // verify second share gets deleted
        folderman->leaveShare(fakeFolder.localPath() + secondSharePath);
        QCOMPARE(incomingShareDeletedSignal.count(), 2);
        QVERIFY(!fakeFolder.remoteModifier().find(secondSharePath));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // Deleting the account sends a request to delete its app token. The reply
        // must finish while fakeQnam still exists, or it reaches a deleted manager.
        QSignalSpy appTokenDeletionFinished(fakeQnam.data(), &QNetworkAccessManager::finished);
        OCC::AccountManager::instance()->deleteAccount(accountState);
        QVERIFY(appTokenDeletionFinished.wait());
    }

    void testCheckPathValidityForNewFolder()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

#ifdef Q_OS_WIN
        Utility::NtfsPermissionLookupRAII ntfs_perm;
#endif
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path()); // we don't want to pollute the user's config file
        QVERIFY(dir.isValid());
        QDir dir2(dir.path());
        QVERIFY(dir2.mkpath("sub/ownCloud1/folder/f"));
        QVERIFY(dir2.mkpath("ownCloud2"));
        QVERIFY(dir2.mkpath("sub/free"));
        QVERIFY(dir2.mkpath("free2/sub"));
        {
            QFile f(dir.path() + "/sub/file.txt");
            const auto openResult = f.open(QFile::WriteOnly);
            if (!openResult) {
                qWarning() << "Failed to create file:" << dir.path() + "/sub/file.txt";
                return;
            }
            f.write("hello");
        }
        QString dirPath = dir2.canonicalPath();

        AccountPtr account = Account::create();
        QUrl url("http://example.de");
        auto *cred = new HttpCredentialsTest("testuser", "secret");
        account->setCredentials(cred);
        account->setUrl( url );

        AccountStatePtr newAccountState(new AccountState(account));
        FolderMan *folderman = FolderMan::instance();
        QCOMPARE(folderman, _fm.get());
        QVERIFY(folderman->addFolder(newAccountState.data(), folderDefinition(dirPath + "/sub/ownCloud1")));
        QVERIFY(folderman->addFolder(newAccountState.data(), folderDefinition(dirPath + "/ownCloud2")));

        const auto folderList = folderman->map();

        for (const auto &folder : folderList) {
            QVERIFY(!folder->isSyncRunning());
        }

        // those should be allowed
        // QString FolderMan::checkPathValidityForNewFolder(const QString& path, const QUrl &serverUrl, bool forNewDirectory).second

        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/sub/free").second, QString());
        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/free2/").second, QString());
        // Not an existing directory -> Ok
        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/sub/bliblablu").second, QString());
        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/sub/free/bliblablu").second, QString());
        // QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/sub/bliblablu/some/more").second, QString());

        // A file -> Error
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/sub/file.txt").second.isNull());

        // There are folders configured in those folders, url needs to be taken into account: -> ERROR
        QUrl url2(url);
        const QString user = account->credentials()->user();
        url2.setUserName(user);

        // The following both fail because they refer to the same account (user and url)
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/sub/ownCloud1", url2).second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/ownCloud2/", url2).second.isNull());

        // The following both fail because they are already sync folders even if for another account
        QUrl url3("http://anotherexample.org");
        url3.setUserName("dummy");
        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/sub/ownCloud1", url3).second, QString("Please choose a different location. %1 is already being used as a sync folder.").arg(QDir::toNativeSeparators(dirPath + "/sub/ownCloud1")));
        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/ownCloud2", url3).second, QString("Please choose a different location. %1 is already being used as a sync folder.").arg(QDir::toNativeSeparators(dirPath + "/ownCloud2")));

        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath).second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/sub/ownCloud1/folder").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/sub/ownCloud1/f").second.isNull());

#ifndef Q_OS_WIN // no links on windows, no permissions
        // make a bunch of links
        QVERIFY(QFile::link(dirPath + "/sub/free", dirPath + "/link1"));
        QVERIFY(QFile::link(dirPath + "/sub", dirPath + "/link2"));
        QVERIFY(QFile::link(dirPath + "/sub/ownCloud1", dirPath + "/link3"));
        QVERIFY(QFile::link(dirPath + "/sub/ownCloud1/folder", dirPath + "/link4"));

        // Ok
        QVERIFY(folderman->checkPathValidityForNewFolder(dirPath + "/link1").second.isNull());
        QVERIFY(folderman->checkPathValidityForNewFolder(dirPath + "/link2/free").second.isNull());

        // Not Ok
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/link2").second.isNull());

        // link 3 points to an existing sync folder. To make it fail, the account must be the same
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/link3", url2).second.isNull());
        // while with a different account, this is fine
        QCOMPARE(folderman->checkPathValidityForNewFolder(dirPath + "/link3", url3).second, QString("Please choose a different location. %1 is already being used as a sync folder.").arg(dirPath + "/link3"));

        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/link4").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/link3/folder").second.isNull());

        // test some non existing sub path (error)
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/sub/ownCloud1/some/sub/path").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/ownCloud2/blublu").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/sub/ownCloud1/folder/g/h").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/link3/folder/neu_folder").second.isNull());

        // Subfolder of links
        QVERIFY(folderman->checkPathValidityForNewFolder(dirPath + "/link1/subfolder").second.isNull());
        QVERIFY(folderman->checkPathValidityForNewFolder(dirPath + "/link2/free/subfolder").second.isNull());

        // Should not have the rights
        QVERIFY(!folderman->checkPathValidityForNewFolder("/").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder("/usr/bin/somefolder").second.isNull());
#endif

#ifdef Q_OS_WIN // drive-letter tests
        if (!QFileInfo("v:/").exists()) {
            QVERIFY(!folderman->checkPathValidityForNewFolder("v:").second.isNull());
            QVERIFY(!folderman->checkPathValidityForNewFolder("v:/").second.isNull());
            QVERIFY(!folderman->checkPathValidityForNewFolder("v:/foo").second.isNull());
        }
        if (QFileInfo("c:/").isWritable()) {
            QVERIFY(folderman->checkPathValidityForNewFolder("c:").second.isNull());
            QVERIFY(folderman->checkPathValidityForNewFolder("c:/").second.isNull());
            QVERIFY(folderman->checkPathValidityForNewFolder("c:/foo").second.isNull());
        }
#endif

        // Invalid paths
        QVERIFY(!folderman->checkPathValidityForNewFolder("").second.isNull());


        // REMOVE ownCloud2 from the filesystem, but keep a folder sync'ed to it.
        QDir(dirPath + "/ownCloud2/").removeRecursively();
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/ownCloud2/blublu").second.isNull());
        QVERIFY(!folderman->checkPathValidityForNewFolder(dirPath + "/ownCloud2/sub/subsub/sub").second.isNull());
    }

    void testFindGoodPathForNewSyncFolder()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        // SETUP

        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path()); // we don't want to pollute the user's config file
        QVERIFY(dir.isValid());
        QDir dir2(dir.path());
        QVERIFY(dir2.mkpath("sub/ownCloud1/folder/f"));
        QVERIFY(dir2.mkpath("ownCloud"));
        QVERIFY(dir2.mkpath("ownCloud2"));
        QVERIFY(dir2.mkpath("ownCloud2/foo"));
        QVERIFY(dir2.mkpath("sub/free"));
        QVERIFY(dir2.mkpath("free2/sub"));
        QString dirPath = dir2.canonicalPath();

        AccountPtr account = Account::create();
        QUrl url("http://example.de");
        auto *cred = new HttpCredentialsTest("testuser", "secret");
        account->setCredentials(cred);
        account->setUrl( url );
        url.setUserName(cred->user());

        AccountStatePtr newAccountState(new AccountState(account));
        FolderMan *folderman = FolderMan::instance();
        QCOMPARE(folderman, _fm.get());
        QVERIFY(folderman->addFolder(newAccountState.data(), folderDefinition(dirPath + "/sub/ownCloud/")));
        QVERIFY(folderman->addFolder(newAccountState.data(), folderDefinition(dirPath + "/ownCloud2/")));

        // TEST

        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/oc", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
                 QString(dirPath + "/oc"));
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/ownCloud", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
                 QString(dirPath + "/ownCloud3"));
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/ownCloud2", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
                 QString(dirPath + "/ownCloud22"));
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/ownCloud2/foo", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
                 QString(dirPath + "/ownCloud2/foo"));
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/ownCloud2/bar", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
                 QString(dirPath + "/ownCloud2/bar"));
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/sub", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
                 QString(dirPath + "/sub2"));

        // REMOVE ownCloud2 from the filesystem, but keep a folder sync'ed to it.
        // We should still not suggest this folder as a new folder.
        QDir(dirPath + "/ownCloud2/").removeRecursively();
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/ownCloud", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
            QString(dirPath + "/ownCloud3"));
        QCOMPARE(folderman->findGoodPathForNewSyncFolder(dirPath + "/ownCloud2", url, FolderMan::GoodPathStrategy::AllowOnlyNewPath),
            QString(dirPath + "/ownCloud22"));
    }

    void testProcessingFileIdsPushNotification()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        QTemporaryDir tempDir;
        ConfigFile::setConfDir(tempDir.path()); // we don't want to pollute the user's config file
        QVERIFY(tempDir.isValid());
        QDir dir(tempDir.path());
        QVERIFY(dir.mkpath("user1_root"));
        QVERIFY(dir.mkpath("user1_subfolder"));
        QVERIFY(dir.mkpath("user2_root"));
        const auto dirPath = dir.canonicalPath();

        const auto createAccount = [](const QString &userName) -> AccountState * {
            auto account = Account::create();
            auto credentials = new FakeCredentials{new FakeQNAM({})};
            credentials->setUserName(userName);
            account->setCredentials(credentials);
            account->setUrl(QUrl{"http://nextcloud.test"});
            return new FakeAccountState(account);
        };

        auto user1 = createAccount("user1");
        auto user2 = createAccount("user2");

        const auto addFolderForTesting = [this, &dirPath](AccountState *account,
                                                          const QString &alias,
                                                          const QString &localPath,
                                                          const QString &targetPath,
                                                          const QByteArray &instanceId,
                                                          const QList<qint64> &fileIds) {
            FolderDefinition definition;
            definition.alias = alias;
            definition.localPath = dirPath + localPath;
            definition.targetPath = targetPath;

            auto folder = _fm->addFolder(account, definition);
            QVERIFY(folder);

            auto journal = folder->journalDb();
            for (const auto &fileId : fileIds) {
                SyncJournalFileRecord record;
                record._fileId = u"%1"_s.arg(fileId, 8, 10, '0'_L1).toLatin1() + instanceId;
                record._modtime = QDateTime::currentSecsSinceEpoch();
                record._path = u"item%1"_s.arg(fileId).toLocal8Bit();
                record._type = ItemTypeFile;
                record._etag = "etag"_ba;
                QVERIFY(journal->setFileRecord(record));
            }
        };

        const auto verifyFolderSyncChangesOnReceivedFileIdNotification = [this](AccountState * const user, const QList<qint64> &fileIds, const QStringList &expectedFolderAliasesToSync) -> void {
            QStringList folderAliasesToBeSynced = {};

            _fm->_scheduledFolders.clear();
            QSignalSpy spy(_fm.get(), &FolderMan::folderSyncStateChange);

            // the account received a push notification about for specific file ids
            _fm->slotProcessFileIdsPushNotification(user->account().get(), fileIds);

            // expect the sync state for all folders of that account containing this file id to change
            QCOMPARE(spy.size(), expectedFolderAliasesToSync.size());

            for (const auto &signalParameters : std::as_const(spy)) {
                QVERIFY(signalParameters.size() == 1);
                const auto folderAlias = signalParameters.front().value<Folder *>()->alias();
                QVERIFY2(
                    expectedFolderAliasesToSync.contains(folderAlias),
                    qPrintable("Unexpected folder alias '%1'; expected were [%2]"_L1.arg(folderAlias, expectedFolderAliasesToSync.join(", ")))
                );
                folderAliasesToBeSynced.append(folderAlias);
            }

            // all expected folders received a sync request!
            folderAliasesToBeSynced.sort();
            QCOMPARE(folderAliasesToBeSynced, expectedFolderAliasesToSync);
        };

        const auto digitLeadingInstanceId = "123xyz987e"_ba;
        const auto numericInstanceId = "123"_ba;
        addFolderForTesting(user1, u"0"_s, u"/user1_root"_s, u"/"_s, digitLeadingInstanceId, {11, 12, 13, 50, 603493314});
        addFolderForTesting(user1, u"1"_s, u"/user1_subfolder"_s, u"/subfolder"_s, digitLeadingInstanceId, {16, 17, 18, 50});
        addFolderForTesting(user2, u"2"_s, u"/user2_root"_s, u"/"_s, numericInstanceId, {21, 22, 23, 50});

        const auto root1 = _fm->folder(u"0"_s);
        const auto subfolder1 = _fm->folder(u"1"_s);
        const auto root2 = _fm->folder(u"2"_s);
        QVERIFY(root1);
        QVERIFY(subfolder1);
        QVERIFY(root2);

        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {404}, {});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {}, {});

        Q_EMIT root1->syncEngine().rootFileIdReceived(10, {});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {404}, {});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {11}, {});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {10}, {u"0"_s});

        Q_EMIT root1->syncEngine().rootFileIdReceived(10, digitLeadingInstanceId);
        Q_EMIT subfolder1->syncEngine().rootFileIdReceived(15, digitLeadingInstanceId);
        Q_EMIT root2->syncEngine().rootFileIdReceived(20, numericInstanceId);

        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {10}, {u"0"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {11}, {u"0"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {13, 11}, {u"0"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {603493314}, {u"0"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {11123}, {});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {15}, {u"1"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {16}, {u"1"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {18, 16}, {u"1"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {15, 11}, {u"0"_s, u"1"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {11, 16, 21}, {u"0"_s, u"1"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {50}, {u"0"_s, u"1"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user1, {20, 21, 22, 23, 404}, {});

        verifyFolderSyncChangesOnReceivedFileIdNotification(user2, {20}, {u"2"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user2, {21}, {u"2"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user2, {23, 21}, {u"2"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user2, {11, 16, 21}, {u"2"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user2, {50}, {u"2"_s});
        verifyFolderSyncChangesOnReceivedFileIdNotification(user2, {10, 11, 17, 18, 404}, {});
    }

    void testUnloadAndDeleteAllFolders()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());
        QVERIFY(dir.isValid());
        QVERIFY(QDir(dir.path()).mkpath(QStringLiteral("folder1")));
        QVERIFY(QDir(dir.path()).mkpath(QStringLiteral("folder2")));

        auto account = Account::create();
        account->setCredentials(new FakeCredentials{new FakeQNAM({})});
        account->setUrl(QUrl(QStringLiteral("http://example.de")));
        auto accountState = new FakeAccountState(account);

        const auto folder1 = FolderMan::instance()->addFolder(accountState, folderDefinition(dir.path() + QStringLiteral("/folder1")));
        const auto folder2 = FolderMan::instance()->addFolder(accountState, folderDefinition(dir.path() + QStringLiteral("/folder2")));
        QVERIFY(folder1);
        QVERIFY(folder2);
        QCOMPARE(FolderMan::instance()->map().count(), 2);

        auto socketApi = FolderMan::instance()->socketApi();

        // verifies that calling slotUnregisterPath twice on the same alias doesn't crash
        socketApi->slotUnregisterPath(folder1->alias());
        socketApi->slotUnregisterPath(folder1->alias());

        FolderMan::instance()->unloadAndDeleteAllFolders();

        QCOMPARE(FolderMan::instance()->map().count(), 0);
    }

    void testSetSyncPausedForAllFolders()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        ConfigFile::setConfDir(dir.path());
        for (const auto &name : {u"folder1"_s, u"folder2"_s, u"unmanaged"_s}) {
            QVERIFY(QDir(dir.path()).mkpath(name));
        }

        const auto account = Account::create();
        account->setCredentials(new FakeCredentials{new FakeQNAM({})});
        account->setUrl(QUrl(u"http://example.de"_s));
        const auto accountState = AccountManager::instance()->addAccount(account);
        const auto cleanupAccount = qScopeGuard([this, accountState] {
            _fm->unloadAndDeleteAllFolders();
            AccountManager::instance()->removeAccountState(accountState);
        });

        // An account state that is not registered with the AccountManager.
        const auto unmanagedAccount = Account::create();
        unmanagedAccount->setCredentials(new FakeCredentials{new FakeQNAM({})});
        unmanagedAccount->setUrl(QUrl(u"http://example.com"_s));
        const auto unmanagedAccountState = new FakeAccountState(unmanagedAccount);

        const auto folder1 = _fm->addFolder(accountState, folderDefinition(dir.path() + u"/folder1"_s));
        const auto folder2 = _fm->addFolder(accountState, folderDefinition(dir.path() + u"/folder2"_s));
        const auto unmanagedFolder = _fm->addFolder(unmanagedAccountState, folderDefinition(dir.path() + u"/unmanaged"_s));
        QVERIFY(folder1);
        QVERIFY(folder2);
        QVERIFY(unmanagedFolder);
        folder2->setSyncPaused(true);

        _fm->setSyncPausedForAllFolders(true);
        QVERIFY(folder1->syncPaused());
        QVERIFY(folder2->syncPaused());
        QCOMPARE(folder1->syncResult().status(), SyncResult::Paused);
        QVERIFY(!unmanagedFolder->syncPaused());

        // Pausing again keeps the folders paused.
        _fm->setSyncPausedForAllFolders(true);
        QVERIFY(folder1->syncPaused());
        QVERIFY(folder2->syncPaused());

        unmanagedFolder->setSyncPaused(true);
        _fm->setSyncPausedForAllFolders(false);
        QVERIFY(!folder1->syncPaused());
        QVERIFY(!folder2->syncPaused());
        QCOMPARE(folder1->syncResult().status(), SyncResult::NotYetStarted);
        QVERIFY(unmanagedFolder->syncPaused());
    }

    void testMacFileProviderModeEnabledConfig()
    {
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());
        QVERIFY(dir.isValid());

        ConfigFile cfg;
        QVERIFY(!cfg.macFileProviderModeEnabledIsSet());
        QVERIFY(!cfg.macFileProviderModeEnabled());

        cfg.setMacFileProviderModeEnabled(true);
        QVERIFY(cfg.macFileProviderModeEnabledIsSet());
        QVERIFY(cfg.macFileProviderModeEnabled());

        cfg.setMacFileProviderModeEnabled(false);
        QVERIFY(cfg.macFileProviderModeEnabledIsSet());
        QVERIFY(!cfg.macFileProviderModeEnabled());
    }

    void testPauseSyncOnMeteredConnection_data()
    {
        QTest::addColumn<bool>("pauseSyncOnMeteredConnection");
        QTest::addColumn<bool>("connectionMetered");
        QTest::addColumn<bool>("expectSyncPaused");

        QTest::newRow("setting off, unmetered connection") << false << false << false;
        QTest::newRow("setting off, metered connection") << false << true << false;
        QTest::newRow("setting on, unmetered connection") << true << false << false;
        QTest::newRow("setting on, metered connection") << true << true << true;
    }

    void testPauseSyncOnMeteredConnection()
    {
        QFETCH(bool, pauseSyncOnMeteredConnection);
        QFETCH(bool, connectionMetered);
        QFETCH(bool, expectSyncPaused);

        QTemporaryDir configDir;
        QVERIFY(configDir.isValid());
        ConfigFile::setConfDir(configDir.path());
        FolderMan::resetInstance();
        _fm = FolderMan::instance();
        QVERIFY(!_fm->pauseSyncOnMeteredConnection());

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto cleanupFolders = qScopeGuard([this] {
            _fm->unloadAndDeleteAllFolders();
        });
        const auto folder = addFolderSyncingRemoteRoot(fakeFolder, configDir.path() + u"/folder"_s);
        QVERIFY(folder);

        _fm->setPauseSyncOnMeteredConnection(pauseSyncOnMeteredConnection);
        _fm->setConnectionMetered(connectionMetered);
        QCOMPARE(_fm->pauseSyncOnMeteredConnection(), pauseSyncOnMeteredConnection);
        QCOMPARE(ConfigFile().pauseSyncOnMeteredConnection(), pauseSyncOnMeteredConnection);
        QCOMPARE(_fm->isSyncPausedForMeteredConnection(), expectSyncPaused);

        _fm->scheduleFolder(folder);
        _fm->slotStartScheduledFolderSync();
        QCOMPARE(_fm->currentSyncFolder() == folder, !expectSyncPaused);
        QCOMPARE(_fm->scheduleQueue().contains(folder), expectSyncPaused);
        QVERIFY(!folder->syncPaused());

        // A newly created FolderMan restores the setting, but not the connection state.
        FolderMan::resetInstance();
        QCOMPARE(FolderMan::instance()->pauseSyncOnMeteredConnection(), pauseSyncOnMeteredConnection);
        QVERIFY(!FolderMan::instance()->isSyncPausedForMeteredConnection());
        _fm = FolderMan::instance();
    }

    void testMeteredConnectionPauseFollowsSetting()
    {
        QTemporaryDir configDir;
        QVERIFY(configDir.isValid());
        ConfigFile::setConfDir(configDir.path());
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto cleanupFolders = qScopeGuard([this] {
            _fm->unloadAndDeleteAllFolders();
        });
        const auto folder = addFolderSyncingRemoteRoot(fakeFolder, configDir.path() + u"/folder"_s);
        QVERIFY(folder);

        QSignalSpy stateChangeSpy(_fm.get(), &FolderMan::folderSyncStateChange);

        // Without the setting a metered connection changes nothing.
        _fm->setConnectionMetered(true);
        QVERIFY(!_fm->isSyncPausedForMeteredConnection());
        QCOMPARE(stateChangeSpy.count(), 0);

        // Enabling the setting while metered pauses at once and refreshes the folder state.
        _fm->setPauseSyncOnMeteredConnection(true);
        QVERIFY(_fm->isSyncPausedForMeteredConnection());
        QCOMPARE(stateChangeSpy.count(), 1);
        QCOMPARE(stateChangeSpy.takeFirst().first().value<Folder *>(), folder);

        // Repeated reports of the same connection state are no transition.
        _fm->setConnectionMetered(true);
        _fm->setPauseSyncOnMeteredConnection(true);
        QCOMPARE(stateChangeSpy.count(), 0);

        // Disabling the setting resumes and schedules the folder.
        _fm->setPauseSyncOnMeteredConnection(false);
        QVERIFY(!_fm->isSyncPausedForMeteredConnection());
        QVERIFY(!stateChangeSpy.isEmpty());
        QVERIFY(_fm->scheduleQueue().contains(folder));
        _fm->slotStartScheduledFolderSync();
        QCOMPARE(_fm->currentSyncFolder(), folder);
    }

    void testMeteredConnectionResumeKeepsManualPause()
    {
        QTemporaryDir configDir;
        QVERIFY(configDir.isValid());
        ConfigFile::setConfDir(configDir.path());
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto cleanupFolders = qScopeGuard([this] {
            _fm->unloadAndDeleteAllFolders();
        });
        const auto automaticFolder = addFolderSyncingRemoteRoot(fakeFolder, configDir.path() + u"/automatic"_s);
        const auto pausedBeforeFolder = addFolderSyncingRemoteRoot(fakeFolder, configDir.path() + u"/pausedBefore"_s);
        const auto pausedWhileMeteredFolder = addFolderSyncingRemoteRoot(fakeFolder, configDir.path() + u"/pausedWhileMetered"_s);
        QVERIFY(automaticFolder);
        QVERIFY(pausedBeforeFolder);
        QVERIFY(pausedWhileMeteredFolder);
        _fm->_scheduledFolders.clear();

        pausedBeforeFolder->setSyncPaused(true);
        _fm->setPauseSyncOnMeteredConnection(true);
        _fm->setConnectionMetered(true);
        QVERIFY(_fm->isSyncPausedForMeteredConnection());
        pausedWhileMeteredFolder->setSyncPaused(true);

        // The metered pause leaves the folders' own pause state alone.
        QVERIFY(!automaticFolder->syncPaused());
        QVERIFY(pausedBeforeFolder->syncPaused());
        QVERIFY(pausedWhileMeteredFolder->syncPaused());

        _fm->scheduleFolder(automaticFolder);
        _fm->slotStartScheduledFolderSync();
        QVERIFY(!_fm->currentSyncFolder());
        QVERIFY(_fm->scheduleQueue().contains(automaticFolder));

        _fm->setConnectionMetered(false);
        QVERIFY(!_fm->isSyncPausedForMeteredConnection());
        QVERIFY(!automaticFolder->syncPaused());
        QVERIFY(pausedBeforeFolder->syncPaused());
        QVERIFY(pausedWhileMeteredFolder->syncPaused());
        QCOMPARE(_fm->scheduleQueue().size(), 1);
        QCOMPARE(_fm->scheduleQueue().head(), automaticFolder);

        _fm->slotStartScheduledFolderSync();
        QCOMPARE(_fm->currentSyncFolder(), automaticFolder);
    }

    void testMeteredConnectionTerminatesRunningSync()
    {
        QTemporaryDir configDir;
        QVERIFY(configDir.isValid());
        ConfigFile::setConfDir(configDir.path());
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.setServerOverride([this](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() == "PROPFIND") {
                return new FakeHangingReply(operation, request, this);
            }
            return nullptr;
        });
        const auto cleanupFolders = qScopeGuard([this] {
            _fm->unloadAndDeleteAllFolders();
        });
        const auto folder = addFolderSyncingRemoteRoot(fakeFolder, configDir.path() + u"/folder"_s);
        QVERIFY(folder);
        _fm->setPauseSyncOnMeteredConnection(true);

        _fm->scheduleFolder(folder);
        _fm->slotStartScheduledFolderSync();
        QCOMPARE(_fm->currentSyncFolder(), folder);
        QTRY_VERIFY(folder->isSyncRunning());

        _fm->setConnectionMetered(true);
        QTRY_VERIFY(!folder->isSyncRunning());
        QVERIFY(!folder->syncPaused());
        QVERIFY(!_fm->scheduleQueue().contains(folder));

        _fm->setConnectionMetered(false);
        QVERIFY(_fm->scheduleQueue().contains(folder));
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    void testFileProviderEtagPollingRequiresConnectedAccount()
    {
        const auto accountState = std::make_unique<FakeAccountState>(Account::create());
        QVERIFY(FolderMan::canPollFileProviderEtag(*accountState));

        const auto disconnectedStates = {
            AccountState::SignedOut,
            AccountState::Disconnected,
            AccountState::ServiceUnavailable,
            AccountState::RedirectDetected,
            AccountState::MaintenanceMode,
            AccountState::NetworkError,
            AccountState::ConfigurationError,
            AccountState::AskingCredentials,
            AccountState::NeedToSignTermsOfService,
        };

        for (const auto state : disconnectedStates) {
            accountState->setStateForTesting(state);
            QVERIFY2(!FolderMan::canPollFileProviderEtag(*accountState),
                qPrintable(AccountState::stateString(state)));
        }
    }

    void testAddFolderRefusedWhenFileProviderModeEnabled()
    {
        FolderMan::resetInstance();
        _fm = FolderMan::instance();

        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());
        QVERIFY(dir.isValid());
        QVERIFY(QDir(dir.path()).mkpath(QStringLiteral("folder1")));

        auto account = Account::create();
        account->setCredentials(new FakeCredentials{new FakeQNAM({})});
        account->setUrl(QUrl(QStringLiteral("http://example.de")));
        auto accountState = new FakeAccountState(account);

        // Classic sync folders and File Provider mode are mutually exclusive.
        ConfigFile().setMacFileProviderModeEnabled(true);
        QVERIFY(!FolderMan::instance()->addFolder(accountState, folderDefinition(dir.path() + QStringLiteral("/folder1"))));
        QCOMPARE(FolderMan::instance()->map().count(), 0);

        ConfigFile().setMacFileProviderModeEnabled(false);
        QVERIFY(FolderMan::instance()->addFolder(accountState, folderDefinition(dir.path() + QStringLiteral("/folder1"))));
        QCOMPARE(FolderMan::instance()->map().count(), 1);

        FolderMan::instance()->unloadAndDeleteAllFolders();
        QCOMPARE(FolderMan::instance()->map().count(), 0);
    }
#endif

#ifdef Q_OS_MACOS
    void testAddFolderStartsAccessFromBookmark()
    {
        FolderMan::resetInstance();
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());
        QVERIFY(dir.isValid());
        QVERIFY(QDir(dir.path()).mkpath(u"folder1"_s));
        const auto localPath = dir.path() + u"/folder1"_s;

        auto account = Account::create();
        account->setCredentials(new FakeCredentials{new FakeQNAM({})});
        account->setUrl(QUrl(u"http://example.de"_s));
        auto accountState = new FakeAccountState(account);

        auto definition = folderDefinition(localPath);
        definition.securityScopedBookmarkData = Utility::createSecurityScopedBookmarkData(localPath);
        QVERIFY(!definition.securityScopedBookmarkData.isEmpty());

        const auto folder = FolderMan::instance()->addFolder(accountState, definition);
        QVERIFY(folder);
        QVERIFY(folder->hasSecurityScopedAccess());
        QVERIFY(!folder->needsSandboxBookmark());

        FolderMan::instance()->unloadAndDeleteAllFolders();
    }

    void testAddFolderWithUnusableBookmarkNeedsSandboxBookmark()
    {
        FolderMan::resetInstance();
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());
        QVERIFY(dir.isValid());
        QVERIFY(QDir(dir.path()).mkpath(u"folder1"_s));

        auto account = Account::create();
        account->setCredentials(new FakeCredentials{new FakeQNAM({})});
        account->setUrl(QUrl(u"http://example.de"_s));
        auto accountState = new FakeAccountState(account);

        auto definition = folderDefinition(dir.path() + u"/folder1"_s);
        definition.securityScopedBookmarkData = "not a bookmark"_ba;

        const auto folder = FolderMan::instance()->addFolder(accountState, definition);
        QVERIFY(folder);
        QVERIFY(!folder->hasSecurityScopedAccess());
        QVERIFY(folder->needsSandboxBookmark());
        QVERIFY(!folder->canSync());

        FolderMan::instance()->unloadAndDeleteAllFolders();
    }
#endif
};

QTEST_GUILESS_MAIN(TestFolderMan)
#include "testfolderman.moc"
