/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 * 
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QScopeGuard>
#include <QSettings>
#include <QTcpServer>
#include <QTcpSocket>
#include <QUuid>
#include <QtTest>
#include <qglobal.h>
#include <qt6keychain/keychain.h>

#include "remotewipe.h"
#include "accountmanager.h"

#include "account.h"
#include "accountstate.h"
#include "configfile.h"
#include "creds/webflowcredentials.h"
#include "folderman.h"
#include "logger.h"
#include "theme.h"

#include "testhelper.h"

#include "syncenginetestutils.h"

using namespace OCC;
using namespace std::chrono_literals;

class TestRemoteWipe: public QObject
{
    Q_OBJECT

    static bool runKeychainJob(QKeychain::Job &job, const QString &key)
    {
        job.setAutoDelete(false);
        job.setInsecureFallback(false);
        job.setKey(key);
        QSignalSpy finished(&job, &QKeychain::Job::finished);
        job.start();
        return !finished.isEmpty() || finished.wait(30s);
    }

    static bool keychainAvailable(const QString &id)
    {
        using namespace Qt::StringLiterals;
        auto probe = QKeychain::ReadPasswordJob(Theme::instance()->appName());
        return runKeychainJob(probe, u"remote-wipe-probe-%1"_s.arg(id)) && probe.error() == QKeychain::EntryNotFound;
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testAcknowledgement_data()
    {
        QTest::addColumn<int>("status");
        QTest::addColumn<QByteArray>("body");
        QTest::addColumn<bool>("accepted");
        QTest::newRow("server-success") << 200 << QByteArray("[]") << true;
        QTest::newRow("missing-token") << 404 << QByteArray("[]") << false;
        QTest::newRow("error") << 200 << QByteArray(R"({"error":"failed"})") << false;
        QTest::newRow("empty-body") << 200 << QByteArray() << false;
    }

    void testAcknowledgement()
    {
        QFETCH(int, status);
        QFETCH(QByteArray, body);
        QFETCH(bool, accepted);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        ConfigFile::setConfDir(dir.path());
        FakeFolder folder{FileInfo::A12_B12_C12_S12()};
        RemoteWipe wipe(folder.account());
        QSignalSpy finished(&wipe, &RemoteWipe::acknowledgementFinished);
        auto *reply = new FakeJsonReply(QNetworkAccessManager::PostOperation, QNetworkRequest{}, &wipe, status, QJsonDocument::fromJson(body));
        wipe._networkReplySuccess = reply;
        connect(reply, &QNetworkReply::finished, &wipe, &RemoteWipe::slotNotifyServerSuccessFinished);
        QTRY_COMPARE(finished.size(), 1);
        QCOMPARE(finished.first().first().toBool(), accepted);
    }

#ifdef Q_OS_WIN
    void testClassicFolderWipeRetriesLockedFile()
    {
        using namespace Qt::StringLiterals;
        QTemporaryDir configDir;
        QTemporaryDir localDir;
        QVERIFY(configDir.isValid());
        QVERIFY(localDir.isValid());
        const auto syncPath = localDir.filePath(u"sync"_s);
        QVERIFY(QDir().mkdir(syncPath));
        ConfigFile::setConfDir(configDir.path());

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        auto *manager = AccountManager::instance();
        auto *state = manager->addAccount(fakeFolder.account());
        auto *folderMan = FolderMan::instance();
        auto *folder = folderMan->addFolder(state, folderDefinition(syncPath));
        QVERIFY(folder);
        const auto alias = folder->alias();

        const auto filePath = QDir(syncPath).filePath(u"locked"_s);
        const auto nativePath = FileSystem::longWinPath(filePath);
        Utility::UniqueHandle lock;
        lock.reset(CreateFileW(reinterpret_cast<const wchar_t *>(nativePath.utf16()),
                               GENERIC_WRITE,
                               FILE_SHARE_READ,
                               nullptr,
                               CREATE_NEW,
                               FILE_ATTRIBUTE_NORMAL,
                               nullptr));
        QVERIFY(lock.get() != INVALID_HANDLE_VALUE);

        QSignalSpy results(folderMan, &FolderMan::wipeDone);
        folderMan->slotWipeFolderForAccount(state);
        QCOMPARE(results.size(), 1);
        QVERIFY(!results.takeFirst().at(1).toBool());
        QVERIFY(!folderMan->map().contains(alias));
        QVERIFY(QFileInfo::exists(filePath));

        QVERIFY(!folderMan->addFolder(state, folderDefinition(syncPath)));

        lock.reset();
        const auto movedPath = localDir.filePath(u"moved"_s);
        QVERIFY(QDir().rename(syncPath, movedPath));
        QVERIFY(QDir().mkdir(syncPath));
        folderMan->slotWipeFolderForAccount(state);
        QCOMPARE(results.size(), 1);
        QVERIFY(!results.takeFirst().at(1).toBool());
        QVERIFY(QDir().rmdir(syncPath));
        QVERIFY(QDir().rename(movedPath, syncPath));

        folderMan->slotWipeFolderForAccount(state);
        QCOMPARE(results.size(), 1);
        QVERIFY(results.takeFirst().at(1).toBool());
        QVERIFY(!QFileInfo::exists(syncPath));
        manager->removeAccountState(state);
    }
#endif

    void testRemoteWipe_data()
    {
        QTest::addColumn<bool>("permanentFailure");
        QTest::newRow("retry-success") << false;
        QTest::newRow("retry-limit") << true;
    }

    void testRemoteWipe()
    {
        QFETCH(bool, permanentFailure);
        auto dir = QTemporaryDir {};
        ConfigFile::setConfDir(dir.path()); // we don't want to pollute the user's config file

        // RemoteWipe needs FolderMan for actually wiping local data
        auto folderMan = FolderMan::instance();
        QVERIFY(folderMan);

        // RemoteWipe also needs an account present in the AccountManager
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        auto account = fakeFolder.account();
        auto accountState = AccountManager::instance()->addAccount(account);

        // retrieve the RemoteWipe instance created from the real AccountState,
        // and replace its QNetworkAccessManager with our own one for testing
        auto remoteWipe = FakeAccountState::remoteWipe(accountState);
        auto fakeQnam = new FakeQNAM({});
        remoteWipe->_networkManager->deleteLater();
        fakeQnam->setParent(remoteWipe);
        remoteWipe->_networkManager = fakeQnam;

        // A failed wipe leaves settings behind even after the folder has been unloaded.
        {
            const auto settings = accountState->settings();
            settings->setValue("Folders/pending/localPath", fakeFolder.localPath());
            settings->sync();
            QSignalSpy results(folderMan, &FolderMan::wipeDone);
            for (auto attempt = 0; attempt < 2; ++attempt) {
                folderMan->slotWipeFolderForAccount(accountState);
                QCOMPARE(results.size(), 1);
                QVERIFY(!results.takeFirst().at(1).toBool());
                QCOMPARE(AccountManager::instance()->accountState(account).data(), accountState);
                QVERIFY(!account->remoteWipeCleanupComplete());
            }
            settings->remove("Folders/pending");
        }

        // let FolderMan know about our sync folder
        FolderMan::instance()->addFolder(accountState, folderDefinition(fakeFolder.localPath()));

        auto tokenDeletes = 0;
        auto acknowledgements = 0;
        auto checks = 0;
        auto providerAttempts = 0;
        auto postedToken = QByteArray{};
        remoteWipe->_wipeFileProvider = [&](AccountState *state) {
            ++providerAttempts;
            return state == accountState && providerAttempts > 1 && !permanentFailure;
        };
        bool revokeAppPassword = false; // whether respond with 401 to requests
        bool doWipe = false;            // whether a remote wipe should be done

        const auto fakeQnamOverride = [&](const QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *device) -> QNetworkReply * {
            if (!revokeAppPassword) {
                qDebug() << "App password not revoked";
                return nullptr;
            }

            const auto requestUrl = request.url();
            const auto requestPath = requestUrl.path();

            if (op == QNetworkAccessManager::Operation::DeleteOperation && requestPath.endsWith("/ocs/v2.php/core/apppassword")) {
                ++tokenDeletes;
                // allow deletion of appPassword to succeed
                return new FakeJsonReply(op, request, this, 200);
            }

            if (doWipe) {
                qDebug() << "Wipe enabled";
                if (requestPath.endsWith("/index.php/core/wipe/check")) {
                    ++checks;
                    return new FakeJsonReply(op, request, this, 200, QJsonDocument::fromJson(R"({"wipe": true})"));
                } else if (requestPath.endsWith("/index.php/core/wipe/success")) {
                    ++acknowledgements;
                    postedToken = device ? device->peek(device->bytesAvailable()) : QByteArray{};
                    return new FakeJsonReply(op, request, this, 200, QJsonDocument::fromJson("[]"));
                }
            }

            qDebug() << "Responding with unauthorised";
            auto errorReply = new FakeErrorReply(op, request, this, 401);
            errorReply->setError(QNetworkReply::AuthenticationRequiredError, QLatin1String("Unauthorised"));

            return errorReply;
        };
        fakeFolder.setServerOverride(fakeQnamOverride);
        fakeQnam->setOverride(fakeQnamOverride);

        const auto localFolderExists = [&fakeFolder]() -> bool {
            return QDir(fakeFolder.localPath()).exists();
        };

        // initial sync to ensure we've had a working connection
        qDebug() << "Test: Initial sync works";
        QVERIFY(fakeFolder.syncOnce());

        // just revoking the app password -> no remote wipe should be done
        qDebug() << "Test: App password revoked, no remote wipe triggered";
        revokeAppPassword = true;
        QVERIFY(!fakeFolder.syncOnce());
        // The fake account has no app password in the keychain.
        remoteWipe->startCheckJobWithAppPassword("password");
        QTRY_VERIFY(!remoteWipe->_networkReplyCheck);
        // ensure the account was not removed and the sync folder is still present
        QCOMPARE(AccountManager::instance()->accounts().size(), 1);
        QVERIFY2(localFolderExists(), "Local sync folder should exist as no wipe was requested");

        // hack for test: close the journal db of FakeFolder, as FolderMan::addFolder creates its own
        // as long as the test DB is open, removing files will break on e.g. Windows
        fakeFolder.syncJournal().close();

        // server tells us to wipe the local data
        qDebug() << "Test: Server tells us to remote wipe";
        doWipe = true;
        // ensure folder exists before performing the wipe
        QVERIFY2(localFolderExists(), "Local sync folder should exist before wiping");
        accountState->signOutByUi();
        QSignalSpy finished(remoteWipe, &RemoteWipe::acknowledgementFinished);
        remoteWipe->startCheckJobWithAppPassword("a+b&c");
        remoteWipe->startCheckJobWithAppPassword("duplicate");
        QTRY_VERIFY(remoteWipe->_retryTimer.isActive());
        QCOMPARE(providerAttempts, 1);
        QCOMPARE(checks, 1);
        QCOMPARE(acknowledgements, 0);
        QCOMPARE(AccountManager::instance()->accountState(account).data(), accountState);
        QVERIFY(!account->remoteWipeCleanupComplete());
        remoteWipe->_retryTimer.start(0);
        if (permanentFailure) {
            QTRY_COMPARE(providerAttempts, 3);
            QCOMPARE(checks, 3);
            QCOMPARE(acknowledgements, 0);
            QVERIFY(!remoteWipe->_retryTimer.isActive());
            QVERIFY(!remoteWipe->_wiping);
            QVERIFY(remoteWipe->_appPassword.isEmpty());
            QCOMPARE(AccountManager::instance()->accountState(account).data(), accountState);
            QVERIFY(!account->remoteWipeCleanupComplete());
            AccountManager::instance()->removeAccountState(accountState);
            return;
        }
        QTRY_COMPARE(finished.size(), 1);
        QVERIFY(finished.first().first().toBool());
        QCOMPARE(checks, 2);
        QCOMPARE(providerAttempts, 2);
        QCOMPARE(acknowledgements, 1);
        QCOMPARE(postedToken, QByteArray("token=a%2Bb%26c"));
        QCOMPARE(tokenDeletes, 0);
        // account should now be gone
        QCOMPARE(AccountManager::instance()->accounts().size(), 0);
        // local folder should now be gone
        QVERIFY2(!localFolderExists(), "Local sync folder should be removed after wiping");
    }

    void testAppPasswordLookup_data()
    {
        using namespace Qt::StringLiterals;
        QTest::addColumn<bool>("storeDav");
        QTest::addColumn<QByteArray>("expected");
        QTest::newRow("prefer-dav-user") << true << "token=dav-token"_ba;
        QTest::newRow("legacy-login") << false << "token=old-token"_ba;
    }

    void testAppPasswordLookup()
    {
        using namespace Qt::StringLiterals;
        QFETCH(bool, storeDav);
        QFETCH(QByteArray, expected);

        const auto id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        if (!keychainAvailable(id)) {
            QSKIP("The system keychain is unavailable or does not answer.");
        }
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        ConfigFile::setConfDir(dir.path());
        QTcpServer server;
        QVERIFY(server.listen(QHostAddress::LocalHost));
        const auto login = u"%1@example.invalid"_s.arg(id);
        const auto account = Account::create();
        QVERIFY(account->setProperty("id", id));
        account->setUrl(QUrl(u"http://127.0.0.1:%1"_s.arg(server.serverPort())));
        account->setCredentials(new WebFlowCredentials(login, u"password"_s));
        account->setCredentialSetting(u"user"_s, login);
        account->setDavUser(id);

        const auto key = [&](const QString &user) {
            return AbstractCredentials::keychainKey(account->url().toString(), user + u"_app-password"_s, account->id());
        };
        const auto cleanup = qScopeGuard([&] {
            for (const auto &user : {id, login}) {
                auto job = QKeychain::DeletePasswordJob(Theme::instance()->appName());
                runKeychainJob(job, key(user));
            }
        });
        auto legacy = QKeychain::WritePasswordJob(Theme::instance()->appName());
        legacy.setBinaryData("old-token"_ba);
        QVERIFY(runKeychainJob(legacy, key(login)));
        QCOMPARE(legacy.error(), QKeychain::NoError);
        if (storeDav) {
            account->writeAppPasswordOnce(u"dav-token"_s);
        }

        AccountState state(account);
        account->handleInvalidCredentials();
        QTRY_VERIFY_WITH_TIMEOUT(server.hasPendingConnections(), 30s);
        auto *const socket = server.nextPendingConnection();
        QTRY_VERIFY(socket->peek(socket->bytesAvailable()).endsWith("\r\n\r\n"_ba + expected));
        QVERIFY(socket->readAll().startsWith("POST /index.php/core/wipe/check "_ba));
        socket->write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 14\r\n\r\n{\"wipe\":false}"_ba);
        socket->disconnectFromHost();
        QTRY_COMPARE(socket->state(), QAbstractSocket::UnconnectedState);
    }

    void testRemoteWipeWithMissingKeychainEntries()
    {
        using namespace Qt::StringLiterals;
        // Unique keys, user and server keep the test away from real keychain entries.
        const auto id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        if (!keychainAvailable(id)) {
            QSKIP("The system keychain is unavailable or does not answer.");
        }

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        ConfigFile::setConfDir(dir.path());
        const auto user = u"remote-wipe-%1"_s.arg(id);
        const auto account = AccountManager::createAccount();
        account->setUrl(QUrl(u"https://%1.invalid"_s.arg(id)));
        account->setCredentials(new WebFlowCredentials(user, u"password"_s));
        // Signing out reloads the user name from the account settings.
        account->setCredentialSetting(u"user"_s, user);
        auto *const accountState = AccountManager::instance()->addAccount(account);
        auto *const remoteWipe = FakeAccountState::remoteWipe(accountState);
        auto *const network = new FakeQNAM({});
        network->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            const auto check = request.url().path().endsWith("/index.php/core/wipe/check"_L1);
            return new FakeJsonReply(op, request, this, 200, QJsonDocument::fromJson(check ? R"({"wipe": true})" : "[]"));
        });
        remoteWipe->_networkManager->deleteLater();
        network->setParent(remoteWipe);
        remoteWipe->_networkManager = network;
        auto fileProviderWiped = false;
        remoteWipe->_wipeFileProvider = [&](AccountState *state) {
            fileProviderWiped = state == accountState;
            return true;
        };

        accountState->signOutByUi();
        QSignalSpy acknowledged(remoteWipe, &RemoteWipe::acknowledgementFinished);
        remoteWipe->startCheckJobWithAppPassword(u"app-password"_s);
        // Keychain operations can take seconds on a busy machine.
        QTRY_COMPARE_WITH_TIMEOUT(acknowledged.size(), 1, 30s);
        QVERIFY(acknowledged.first().first().toBool());
        QVERIFY(fileProviderWiped);
        QVERIFY(!AccountManager::instance()->accountState(account));
    }
};

QTEST_GUILESS_MAIN(TestRemoteWipe)
#include "testremotewipe.moc"
