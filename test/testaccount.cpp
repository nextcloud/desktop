/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2017 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QScopeGuard>
#include <QTemporaryDir>
#include <QtTest>
#include <qglobal.h>

#include "account.h"
#include "accountstate.h"
#include "httplogger.h"
#include "logger.h"
#include "syncenginetestutils.h"

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

class ApprovingSslErrorHandler : public AbstractSslErrorHandler
{
public:
    bool handleErrors(QList<QSslError> errors, const QSslConfiguration &, QList<QSslCertificate> *certs, AccountPtr) override
    {
        for (const auto &error : std::as_const(errors)) {
            certs->append(error.certificate());
        }
        return true;
    }
};

QSslCertificate loadTestCertificate()
{
    QFile certificateFile(QFINDTESTDATA("e2etestsfakecert.pem"));
    if (!certificateFile.open(QFile::ReadOnly)) {
        return QSslCertificate{};
    }
    return QSslCertificate{certificateFile.readAll(), QSsl::Pem};
}

void verifyCertificateTrustedOnlyBy(const QSslCertificate &certificate, const AccountPtr &trustingAccount)
{
    QVERIFY(trustingAccount->approvedCerts().contains(certificate));
    QVERIFY(!QSslConfiguration::defaultConfiguration().caCertificates().contains(certificate));

    const auto otherAccount = Account::create();
    QVERIFY(!otherAccount->approvedCerts().contains(certificate));
    QVERIFY(!otherAccount->getOrCreateSslConfig().caCertificates().contains(certificate));
}

}

class TestAccount: public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void internalLinkUrl_data()
    {
        QTest::addColumn<QString>("baseUrl");
        QTest::addColumn<QVariantMap>("capabilities");
        QTest::addColumn<QByteArray>("fileId");
        QTest::addColumn<QString>("expectedUrl");

        const auto globalScale = QVariantMap{{u"globalscale"_s, QVariantMap{{u"token"_s, u"abc123"_s}}}};
        QTest::newRow("ordinary") << u"https://example.com"_s << QVariantMap{} << "42"_ba << u"https://example.com/index.php/f/42"_s;
        QTest::newRow("older-gss") << u"https://example.com"_s << QVariantMap{{u"globalscale"_s, QVariantMap{{u"enabled"_s, true}}}} << "42"_ba
                                   << u"https://example.com/index.php/f/42"_s;
        QTest::newRow("gss-token") << u"https://example.com"_s << globalScale << "42"_ba << u"https://example.com/index.php/gf/abc123/42"_s;
        QTest::newRow("subdirectory") << u"https://example.com/nextcloud/"_s << globalScale << "42"_ba
                                      << u"https://example.com/nextcloud/index.php/gf/abc123/42"_s;
        QTest::newRow("ordinary-subdirectory") << u"https://example.com/nextcloud"_s << QVariantMap{} << "42"_ba
                                               << u"https://example.com/nextcloud/index.php/f/42"_s;
        QTest::newRow("empty-token") << u"https://example.com"_s << QVariantMap{{u"globalscale"_s, QVariantMap{{u"token"_s, QString{}}}}} << "42"_ba
                                     << u"https://example.com/index.php/f/42"_s;
        QTest::newRow("malformed-token") << u"https://example.com"_s << QVariantMap{{u"globalscale"_s, QVariantMap{{u"token"_s, 123}}}} << "42"_ba
                                         << u"https://example.com/index.php/f/42"_s;
        QTest::newRow("encoded-token") << u"https://example.com"_s << QVariantMap{{u"globalscale"_s, QVariantMap{{u"token"_s, u"a/b?#%"_s}}}} << "42"_ba
                                       << u"https://example.com/index.php/gf/a%2Fb%3F%23%25/42"_s;
        QTest::newRow("encoded-base-path") << u"https://example.com/cloud%20files/"_s << globalScale << "42"_ba
                                           << u"https://example.com/cloud%20files/index.php/gf/abc123/42"_s;
        QTest::newRow("encoded-id") << u"https://example.com"_s << globalScale << "42/7?#%"_ba << u"https://example.com/index.php/gf/abc123/42%2F7%3F%23%25"_s;
        QTest::newRow("empty-id") << u"https://example.com"_s << globalScale << QByteArray{} << QString{};
        QTest::newRow("empty-id-without-gss") << u"https://example.com"_s << QVariantMap{} << QByteArray{} << QString{};
    }

    void internalLinkUrl()
    {
        QFETCH(QString, baseUrl);
        QFETCH(QVariantMap, capabilities);
        QFETCH(QByteArray, fileId);
        QFETCH(QString, expectedUrl);
        const auto account = Account::create();
        account->setUrl(QUrl{baseUrl});
        account->setCapabilities(capabilities);
        QCOMPARE(account->internalLinkUrl(fileId).toString(QUrl::FullyEncoded), expectedUrl);
    }

    void testAccountDavPath_unitialized_noCrash()
    {
        AccountPtr account = Account::create();
        [[maybe_unused]] const auto davPath = account->davPath();
    }

    void testAccount_isPublicShareLink_data()
    {
        QTest::addColumn<QString>("url");
        QTest::addColumn<bool>("expectedResult");
        QTest::addColumn<QString>("expectedDavUser");

        QTest::newRow("plain URL") << "https://example.com" << false << "";
        QTest::newRow("plain URL, trailing slash") << "https://example.com/" << false << "";
        QTest::newRow("share link") << "https://example.com/s/rPZLaTKfWct37Nd" << true << "rPZLaTKfWct37Nd";
        QTest::newRow("share link, trailing slash") << "https://example.com/s/rPZLaTKfWct37Nd/" << false << "";
        QTest::newRow("subpath containing /s/ (looks like share link)") << "https://example.com/s/nextcloud" << true << "nextcloud";
        QTest::newRow("subpath containing /s/, trailing slash") << "https://example.com/s/nextcloud/" << false << "";
        QTest::newRow("subpath containing /s/, share link") << "https://example.com/s/nextcloud/s/rPZLaTKfWct37Nd" << true << "rPZLaTKfWct37Nd";
        QTest::newRow("subpath containing /s/, share link, trailing slash") << "https://example.com/s/nextcloud/s/rPZLaTKfWct37Nd/" << false << "";
    }

    void testAccount_isPublicShareLink()
    {
        AccountPtr account = Account::create();

        QFETCH(QString, url);
        QFETCH(bool, expectedResult);
        QFETCH(QString, expectedDavUser);

        account->setUrl(QUrl{url});
        QCOMPARE(account->isPublicShareLink(), expectedResult);
        QCOMPARE(account->davUser(), expectedDavUser);
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    void testFileProviderDomainVolumeUuid()
    {
        const auto account = Account::create();
        QSignalSpy saveSpy(account.data(), &Account::wantsAccountSaved);

        QVERIFY(account->fileProviderDomainVolumeUuid().isEmpty());

        const auto volumeUuid = u"A1B2C3D4-E5F6-47A8-9012-3456789ABCDE"_s;
        account->setFileProviderDomainVolumeUuid(volumeUuid);
        QCOMPARE(account->fileProviderDomainVolumeUuid(), volumeUuid);
        QCOMPARE(saveSpy.count(), 1);

        account->setFileProviderDomainVolumeUuid(volumeUuid);
        QCOMPARE(saveSpy.count(), 1);

        account->setFileProviderDomainVolumeUuid({});
        QVERIFY(account->fileProviderDomainVolumeUuid().isEmpty());
        QCOMPARE(saveSpy.count(), 2);

        const QByteArray bookmark("test-bookmark");
        account->setFileProviderDomainVolumeBookmark(bookmark);
        QCOMPARE(account->fileProviderDomainVolumeBookmark(), bookmark);
        QCOMPARE(saveSpy.count(), 3);

        account->setFileProviderDomainVolumeBookmark(bookmark);
        QCOMPARE(saveSpy.count(), 3);

        account->setFileProviderDomainVolumeBookmark({});
        QVERIFY(account->fileProviderDomainVolumeBookmark().isEmpty());
        QCOMPARE(saveSpy.count(), 4);
    }
#endif

    void testAccount_setLimitSettings_globalNetworkLimitFallback()
    {
        using LimitSetting = Account::AccountNetworkTransferLimitSetting;
        AccountPtr account = Account::create();

        const auto setLimitSettings = [account](const LimitSetting setting) -> void {
            account->setDownloadLimitSetting(setting);
            account->setUploadLimitSetting(setting);
        };

        const auto verifyLimitSettings = [account](const LimitSetting expectedSetting) -> void {
            QCOMPARE_EQ(expectedSetting, account->downloadLimitSetting());
            QCOMPARE_EQ(expectedSetting, account->uploadLimitSetting());
        };

        // the default setting should be NoLimit
        verifyLimitSettings(LimitSetting::NoLimit);

        // changing it to ManualLimit should succeed
        setLimitSettings(LimitSetting::ManualLimit);
        verifyLimitSettings(LimitSetting::ManualLimit);

        // changing it to AutoLimit should fall back to NoLimit
        setLimitSettings(LimitSetting::AutoLimit);
        verifyLimitSettings(LimitSetting::NoLimit);

        // changing it to LegacyGlobalLimit (-2) should fall back to NoLimit
        setLimitSettings(LimitSetting::LegacyGlobalLimit);
        verifyLimitSettings(LimitSetting::NoLimit);
    }

    void testAccount_approveCertificateOnSslError_staysPerAccount()
    {
        const auto certificate = loadTestCertificate();
        QVERIFY(!certificate.isNull());
        QVERIFY(!QSslConfiguration::defaultConfiguration().caCertificates().contains(certificate));

        const auto account = Account::create();
        account->setUrl(QUrl{u"https://example.com"_s});
        account->setSslErrorHandler(new ApprovingSslErrorHandler);

        FakeHangingReply reply{QNetworkAccessManager::GetOperation, QNetworkRequest{account->url()}, nullptr};
        account->slotHandleSslErrors(&reply, {QSslError{QSslError::SelfSignedCertificate, certificate}});

        verifyCertificateTrustedOnlyBy(certificate, account);
    }

    void testAccount_sslErrorLogContext_data()
    {
        QTest::addColumn<bool>("metadataOnly");
        QTest::newRow("ordinary request") << false;
        QTest::newRow("metadata-only request") << true;
    }

    void testAccount_sslErrorLogContext()
    {
        QFETCH(bool, metadataOnly);

        const auto certificate = loadTestCertificate();
        QVERIFY(!certificate.isNull());

        const auto account = Account::create();
        account->setUrl(QUrl{u"https://account.invalid/s/fixture-tls-account-token"_s});

        const auto sharePath = u"/ocs/v2.php/apps/files_sharing/api/v1/shares"_s;
        auto request = QNetworkRequest{QUrl{u"https://fixture-tls-user:fixture-tls-password@tls-test.invalid"_s + sharePath + u"?query=fixture-tls-query"_s}};
        const auto requestId = "fixture-tls-request-id"_ba;
        request.setRawHeader("X-Request-ID"_ba, requestId);
        request.setAttribute(HttpLogger::MetadataOnlyAttribute, metadataOnly);
        auto reply = FakeHangingReply{QNetworkAccessManager::GetOperation, request, nullptr};

        static thread_local QStringList logs;
        logs.clear();
        const auto previousHandler = qInstallMessageHandler([](QtMsgType, const QMessageLogContext &context, const QString &message) {
            if (QByteArrayView{context.category} == "nextcloud.sync.account"_ba) {
                logs.append(message);
            }
        });
        const auto restoreHandler = qScopeGuard([previousHandler] {
            qInstallMessageHandler(previousHandler);
        });

        account->slotHandleSslErrors(&reply, {QSslError{QSslError::SelfSignedCertificate, certificate}});

        const auto messages = logs.join(u'\n');
        QVERIFY(!messages.contains(u"fixture-tls-user"_s));
        QVERIFY(!messages.contains(u"fixture-tls-password"_s));
        QVERIFY(!messages.contains(u"fixture-tls-account-token"_s));
        if (metadataOnly) {
            QVERIFY(messages.contains(QLatin1StringView{requestId}));
            QVERIFY(!messages.contains(u"tls-test.invalid"_s));
            QVERIFY(!messages.contains(u"account.invalid"_s));
            QVERIFY(!messages.contains(u"fixture-tls-query"_s));
        } else {
            QVERIFY(messages.contains(u"https://tls-test.invalid"_s + sharePath));
        }
    }

    void testAccount_setApprovedCerts_staysPerAccount()
    {
        const auto certificate = loadTestCertificate();
        QVERIFY(!certificate.isNull());
        QVERIFY(!QSslConfiguration::defaultConfiguration().caCertificates().contains(certificate));

        const auto account = Account::create();
        account->setApprovedCerts({certificate});

        verifyCertificateTrustedOnlyBy(certificate, account);
    }

    void testAccount_listRemoteFolder_data()
    {
        QTest::addColumn<QString>("remotePath");
        QTest::addColumn<QString>("subPath");
        QTest::addColumn<QStringList>("expectedPaths");

        QTest::newRow("root = /; requesting ''") << "" << "" << QStringList{ "A", "B", "C", "S" };
        QTest::newRow("root = /; requesting A/") << "" << "A/" << QStringList{ "A/a1", "A/a2", "A/sub1" };
        QTest::newRow("root = /; requesting A/sub1/") << "" << "A/sub1/" << QStringList{ "A/sub1/sub2" };
        QTest::newRow("root = /; requesting A/sub1/sub2") << "" << "A/sub1/sub2/" << QStringList{};
        QTest::newRow("root = /; requesting A/sub_nodownload/") << "" << "A/sub_nodownload/" << QStringList{};
        QTest::newRow("root = /A; requesting A/") << "/A" << "A/" << QStringList{ "a1", "a2", "sub1" };
        QTest::newRow("root = /A; requesting A/sub1") << "/A" << "A/sub1/" << QStringList{ "sub1/sub2" };
        QTest::newRow("root = /A; requesting A/sub1/sub2") << "/A" << "A/sub1/sub2/" << QStringList{};
        QTest::newRow("root = /A; requesting A/sub_nodownload/") << "/A" << "A/sub_nodownload/" << QStringList{};
        QTest::newRow("root = /shared_nodownload; requesting shared_nodownload/") << "/shared_nodownload" << "shared_nodownload/" << QStringList{};
    }

    void testAccount_listRemoteFolder()
    {
        QFETCH(QString, remotePath);
        QFETCH(QString, subPath);
        QFETCH(QStringList, expectedPaths);

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.remoteModifier().mkdir("A/sub1");
        fakeFolder.remoteModifier().mkdir("A/sub1/sub2");
        fakeFolder.remoteModifier().mkdir("A/sub1/sub2");

        // prepare shares that are not allowed to be downloaded
        std::function<void(FileInfo &)> makeSharedNoDownload;
        makeSharedNoDownload = [&makeSharedNoDownload](FileInfo &fileInfo) -> void {
            fileInfo.isShared = true;
            fileInfo.downloadForbidden = true;
            for (auto &subItem : fileInfo.children) {
                makeSharedNoDownload(subItem);
            }
        };
        FileInfo sharedNoDownload { "shared_nodownload"_L1, { { "file1"_L1, 32 }, { "file2"_L1, 32 } } };
        FileInfo sharedNoDownloadSub { "subdir"_L1, { { "file3"_L1, 32 }, { "file4"_L1, 32 } } };
        FileInfo aSubSharedNoDownload { "sub_nodownload"_L1, { { "file4"_L1, 32 }, { "file5"_L1, 32 } } };
        sharedNoDownload.children.insert(sharedNoDownloadSub.name, std::move(sharedNoDownloadSub));
        makeSharedNoDownload(sharedNoDownload);
        makeSharedNoDownload(aSubSharedNoDownload);
        fakeFolder.remoteModifier().children.insert(sharedNoDownload.name, std::move(sharedNoDownload));
        fakeFolder.remoteModifier().find("A")->children.insert(aSubSharedNoDownload.name, std::move(aSubSharedNoDownload));

        const auto account = fakeFolder.account();

        QEventLoop localEventLoop;
        auto lsPropPromise = QPromise<OCC::PlaceholderCreateInfo>{};
        auto lsPropFuture = lsPropPromise.future();
        auto lsPropFutureWatcher = QFutureWatcher<OCC::PlaceholderCreateInfo>{};
        lsPropFutureWatcher.setFuture(lsPropFuture);

        QList<QString> receivedPaths;

        QObject::connect(&lsPropFutureWatcher, &QFutureWatcher<QStringList>::finished,
                            &localEventLoop, [&localEventLoop] () {
                                qInfo() << "ls prop finished";
                                localEventLoop.quit();
                            });

        QObject::connect(&lsPropFutureWatcher, &QFutureWatcher<QStringList>::resultReadyAt,
                            &localEventLoop, [&receivedPaths, &lsPropFutureWatcher] (int resultIndex) {
                                qInfo() << "ls prop result at index" << resultIndex;
                                const auto &newResultEntries = lsPropFutureWatcher.resultAt(resultIndex);
                                receivedPaths.append(newResultEntries.fullPath);
                            });

        fakeFolder.syncJournal().clearFileTable(); // pretend we only need to fetch placeholders

        account->listRemoteFolder(&lsPropPromise, remotePath, subPath, &fakeFolder.syncJournal());
        localEventLoop.exec();

        receivedPaths.sort();
        expectedPaths.sort();
        QCOMPARE_EQ(receivedPaths, expectedPaths);
    }
};

QTEST_GUILESS_MAIN(TestAccount)
#include "testaccount.moc"
