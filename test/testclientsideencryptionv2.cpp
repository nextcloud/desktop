/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "clientsideencryption.h"
#include "encryptedfoldermetadatahandler.h"
#include "filesystem.h"
#include "foldermetadata.h"
#include "syncenginetestutils.h"
#include "updatee2eefoldermetadatajob.h"
#include <QUrlQuery>
#include <QtTest>

#include <limits>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{
constexpr auto e2eeApiPath = "/ocs/v2.php/apps/end_to_end_encryption/api/v2/";
constexpr auto httpTooManyRequests = 429;
}

class TestClientSideEncryptionV2 : public QObject
{
    Q_OBJECT

    QScopedPointer<FakeQNAM> _fakeQnam;
    QScopedPointer<FolderMetadata> _parsedMetadataWithFileDrop;
    QScopedPointer<FolderMetadata> _parsedMetadataAfterProcessingFileDrop;

    AccountPtr _account;
    AccountPtr _secondAccount;

    QSslCertificate _certificate;
    QByteArray _privateKey;

    void enableEndToEndEncryption(FakeFolder &fakeFolder) const
    {
        fakeFolder.account()->setCapabilities(QVariantMap{
            {u"end-to-end-encryption"_s, QVariantMap{{u"enabled"_s, true}, {u"api-version"_s, u"2.0"_s}}},
        });
        fakeFolder.account()->e2e()->setCertificate(_certificate);
        fakeFolder.account()->e2e()->setPrivateKey(_privateKey);
    }

    [[nodiscard]] bool setupEncryptedFolder(FakeFolder &fakeFolder) const
    {
        enableEndToEndEncryption(fakeFolder);
        fakeFolder.remoteModifier().mkdir(u"enc"_s);
        SyncJournalFileRecord record;
        if (!fakeFolder.syncOnce() || !fakeFolder.syncJournal().getFileRecord(u"enc"_s, &record) || !record.isValid()) {
            return false;
        }
        record._e2eEncryptionStatus = SyncJournalFileRecord::EncryptionStatus::EncryptedMigratedV2_0;
        return static_cast<bool>(fakeFolder.syncJournal().setFileRecord(record));
    }

    enum class Refusal {
        None,
        Fetch,
        Lock,
        Upload,
        UploadAndUnlock,
        LostUploadReply,
    };

    bool mockMetadataRequests(FakeFolder &fakeFolder, Refusal refusal, QList<QUrl> &unlockRequests)
    {
        QFile lockReplyFile(u"fake2eelocksucceeded.json"_s);
        if (!lockReplyFile.open(QFile::ReadOnly)) {
            return false;
        }
        const auto lockReply = lockReplyFile.readAll();

        fakeFolder.setServerOverride(
            [this, refusal, lockReply, &unlockRequests](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
                const auto path = req.url().path();
                if (!path.contains(QLatin1StringView{e2eeApiPath})) {
                    return nullptr;
                }
                if (path.contains(u"/meta-data/"_s)) {
                    if (op == QNetworkAccessManager::GetOperation) {
                        return new FakeErrorReply(op, req, this, refusal == Refusal::Fetch ? httpTooManyRequests : HttpErrorCodeNotFound);
                    }
                    if (op == QNetworkAccessManager::PostOperation) {
                        if (refusal == Refusal::LostUploadReply) {
                            return new FakeErrorReply(op, req, this, HttpErrorCodeNone);
                        }
                        if (refusal == Refusal::Upload || refusal == Refusal::UploadAndUnlock) {
                            return new FakeErrorReply(op, req, this, httpTooManyRequests);
                        }
                        return new FakePayloadReply(op, req, "{}", this);
                    }
                }
                if (path.contains(u"/lock/"_s) && op == QNetworkAccessManager::PostOperation) {
                    if (refusal == Refusal::Lock) {
                        return new FakeErrorReply(op, req, this, httpTooManyRequests);
                    }
                    return new FakePayloadReply(op, req, lockReply, this);
                }
                if (path.contains(u"/lock/"_s) && op == QNetworkAccessManager::DeleteOperation) {
                    unlockRequests.append(req.url());
                    if (refusal == Refusal::UploadAndUnlock) {
                        return new FakeErrorReply(op, req, this, 500);
                    }
                    return new FakePayloadReply(op, req, "{}", this);
                }
                return nullptr;
            });
        return true;
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);

        QVariantMap fakeCapabilities;
        fakeCapabilities[QStringLiteral("end-to-end-encryption")] = QVariantMap{
            {QStringLiteral("enabled"), true},
            {QStringLiteral("api-version"), "2.0"}
        };
        const QUrl fakeUrl("http://example.de");

        {
            _account = Account::create();
            _fakeQnam.reset(new FakeQNAM({}));
            const auto cred = new FakeCredentials{_fakeQnam.data()};
            cred->setUserName("test");
            _account->setCredentials(cred);
            _account->setUrl(fakeUrl);
            _account->setCapabilities(fakeCapabilities);
        }
        {
            // make a second fake account so we can share metadata to it later
            _secondAccount = Account::create();
            _fakeQnam.reset(new FakeQNAM({}));
            const auto credSecond = new FakeCredentials{_fakeQnam.data()};
            credSecond->setUserName("sharee");
            _secondAccount->setCredentials(credSecond);
            _secondAccount->setUrl(fakeUrl);
            _secondAccount->setCapabilities(fakeCapabilities);        
        }

        QSslCertificate cert;
        QSslKey publicKey;
        QByteArray privateKey;

        {
            QFile e2eTestFakeCert(QStringLiteral("e2etestsfakecert.pem"));
            QVERIFY(e2eTestFakeCert.open(QFile::ReadOnly));
            cert = QSslCertificate(e2eTestFakeCert.readAll());
        }
        {
            QFile e2etestsfakecertpublickey(QStringLiteral("e2etestsfakecertpublickey.pem"));
            QVERIFY(e2etestsfakecertpublickey.open(QFile::ReadOnly));
            publicKey = QSslKey(e2etestsfakecertpublickey.readAll(), QSsl::KeyAlgorithm::Rsa, QSsl::EncodingFormat::Pem, QSsl::KeyType::PublicKey);
            e2etestsfakecertpublickey.close();
        }
        {
            QFile e2etestsfakecertprivatekey(QStringLiteral("e2etestsfakecertprivatekey.pem"));
            QVERIFY(e2etestsfakecertprivatekey.open(QFile::ReadOnly));
            privateKey = e2etestsfakecertprivatekey.readAll();
        }

        QVERIFY(!cert.isNull());
        QVERIFY(!publicKey.isNull());
        QVERIFY(!privateKey.isEmpty());

        _account->e2e()->setCertificate(cert);
        _account->e2e()->setPrivateKey(privateKey);
        _certificate = cert;
        _privateKey = privateKey;

        _secondAccount->e2e()->setCertificate(cert);
        _secondAccount->e2e()->setPrivateKey(privateKey);
        
    }

    void testInitializeNewRootFolderMetadataThenEncryptAndDecrypt()
    {
        QScopedPointer<FolderMetadata> metadata(new FolderMetadata(_account, "/", FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        metadataSetupCompleteSpy.wait();
        QCOMPARE(metadataSetupCompleteSpy.count(), 1);
        QVERIFY(metadata->isValid());

        const auto fakeFileName = "fakefile.txt";

        FolderMetadata::EncryptedFile encryptedFile;
        encryptedFile.encryptionKey = EncryptionHelper::generateRandom(16);
        encryptedFile.encryptedFilename = EncryptionHelper::generateRandomFilename();
        encryptedFile.originalFilename = fakeFileName;
        encryptedFile.mimetype = "application/octet-stream";
        encryptedFile.initializationVector = EncryptionHelper::generateRandom(16);
        QVERIFY(metadata->addEncryptedFile(encryptedFile));

        const auto encryptedMetadata = metadata->encryptedMetadata();
        QVERIFY(!encryptedMetadata.isEmpty());

        const auto signature = metadata->metadataSignature();
        QVERIFY(!signature.isEmpty());

        const auto metaDataDoc = QJsonDocument::fromJson(encryptedMetadata);
        const auto folderUsers = metaDataDoc["users"].toArray();
        QVERIFY(!folderUsers.isEmpty());

        auto isCurrentUserPresentAndCanDecrypt = false;
        for (auto it = folderUsers.constBegin(); it != folderUsers.constEnd(); ++it) {
            const auto folderUserObject = it->toObject();
            const auto userId = folderUserObject.value("userId").toString();

            if (userId != _account->davUser()) {
                continue;
            }

            const auto certificatePem = folderUserObject.value("certificate").toString().toUtf8();
            const auto certificate = QSslCertificate{certificatePem};
            const auto encryptedMetadataKey = QByteArray::fromBase64(folderUserObject.value("encryptedMetadataKey").toString().toUtf8());

            if (!encryptedMetadataKey.isEmpty()) {
                const auto decryptedMetadataKey = metadata->decryptDataWithPrivateKey(encryptedMetadataKey, _account->e2e()->certificateSha256Fingerprint());
                if (decryptedMetadataKey.isEmpty()) {
                    break;
                }
                
                const auto metadataObj = metaDataDoc.object()["metadata"].toObject();

                const auto cipherTextEncrypted = metadataObj["ciphertext"].toString().toLocal8Bit();

                // for compatibility, the format is "cipheredpart|initializationVector", so we need to extract the "cipheredpart"
                const auto cipherTextPartExtracted = cipherTextEncrypted.split('|').at(0);

                const auto nonce = QByteArray::fromBase64(metadataObj["nonce"].toString().toLocal8Bit());

                const auto cipherTextDecrypted =
                    EncryptionHelper::decryptThenUnGzipData(decryptedMetadataKey, QByteArray::fromBase64(cipherTextPartExtracted), nonce);
                if (cipherTextDecrypted.isEmpty()) {
                    break;
                }

                const auto cipherTextDocument = QJsonDocument::fromJson(cipherTextDecrypted);
                const auto files = cipherTextDocument.object()["files"].toObject();

                if (files.isEmpty()) {
                    break;
                }

                const auto parsedEncryptedFile = metadata->parseEncryptedFileFromJson(files.keys().first(), files.value(files.keys().first()));

                QCOMPARE(parsedEncryptedFile.originalFilename, fakeFileName);

                isCurrentUserPresentAndCanDecrypt = true;
                break;
            }
        }
        QEXPECT_FAIL("", "to be fixed later or removed entirely", Continue);
        QVERIFY(isCurrentUserPresentAndCanDecrypt);

        auto encryptedMetadataCopy = encryptedMetadata;
        encryptedMetadataCopy.replace("\"", "\\\""); 

        QJsonDocument ocsDoc = QJsonDocument::fromJson(QStringLiteral("{\"ocs\": {\"data\": {\"meta-data\": \"%1\"}}}").arg(QString::fromUtf8(encryptedMetadataCopy)).toUtf8());
        

        QScopedPointer<FolderMetadata> metadataFromJson(new FolderMetadata(_account, "/",
            ocsDoc.toJson(),
            RootEncryptedFolderInfo::makeDefault(), signature, FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupExistingCompleteSpy(metadataFromJson.data(), &FolderMetadata::setupComplete);
        metadataSetupExistingCompleteSpy.wait();
        QCOMPARE(metadataSetupExistingCompleteSpy.count(), 1);
        QEXPECT_FAIL("", "to be fixed later or removed entirely", Continue);
        QVERIFY(metadataFromJson->isValid());
    }

    void testFolderMetadataWithEmptySignatureDecryptFails()
    {
        QScopedPointer<FolderMetadata> metadata(new FolderMetadata(_account, "/", FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        metadataSetupCompleteSpy.wait();
        QCOMPARE(metadataSetupCompleteSpy.count(), 1);
        QVERIFY(metadata->isValid());

        const auto encryptedMetadata = metadata->encryptedMetadata();
        QVERIFY(!encryptedMetadata.isEmpty());

        const auto signature = metadata->metadataSignature();
        QVERIFY(!signature.isEmpty());

        auto encryptedMetadataCopy = encryptedMetadata;
        encryptedMetadataCopy.replace("\"", "\\\"");

        const QJsonDocument ocsDoc = QJsonDocument::fromJson(QStringLiteral("{\"ocs\": {\"data\": {\"meta-data\": \"%1\"}}}")
                                                           .arg(QString::fromUtf8(encryptedMetadataCopy)).toUtf8());

        const QByteArray emptySignature = {};
        QScopedPointer<FolderMetadata> metadataFromJson(new FolderMetadata(_account, "/",
                                                                           ocsDoc.toJson(),
                                                                           RootEncryptedFolderInfo::makeDefault(),
                                                                           emptySignature,
                                                                           FolderMetadata::FolderType::Root));

        QSignalSpy metadataSetupExistingCompleteSpy(metadataFromJson.data(), &FolderMetadata::setupComplete);
        metadataSetupExistingCompleteSpy.wait();
        QCOMPARE(metadataSetupExistingCompleteSpy.count(), 1);

        QVERIFY(metadataFromJson->metadataSignature().isEmpty());
        QVERIFY(metadataFromJson->binaryMetadataKeyForDecryption().isEmpty());
        QVERIFY(!metadataFromJson->isValid());
    }

    void testOriginalFilenameValidation_data()
    {
        QTest::addColumn<QString>("originalFilename");
        QTest::addColumn<bool>("isValid");

        QTest::newRow("plain file") << QStringLiteral("document.txt") << true;
        QTest::newRow("plain folder") << QStringLiteral("Documents") << true;
        QTest::newRow("hidden file") << QStringLiteral(".hidden") << true;
        QTest::newRow("empty") << QString() << false;
        QTest::newRow("current directory") << QStringLiteral(".") << false;
        QTest::newRow("parent directory") << QStringLiteral("..") << false;
        QTest::newRow("relative traversal") << QStringLiteral("../../poc_dir") << false;
        QTest::newRow("embedded slash") << QStringLiteral("folder/file.txt") << false;
        QTest::newRow("absolute path") << QStringLiteral("/tmp/poc") << false;
        QTest::newRow("backslash") << QStringLiteral("folder\\file.txt") << false;
        QTest::newRow("null byte") << QStringLiteral("file") + QChar(0) + QStringLiteral("name") << false;
    }

    void testOriginalFilenameValidation()
    {
        QFETCH(QString, originalFilename);
        QFETCH(bool, isValid);

        QCOMPARE(FolderMetadata::isOriginalFilenameValid(originalFilename), isValid);
    }

    void testParseEncryptedFileFromJsonRejectsUnsafeOriginalFilename_data()
    {
        testOriginalFilenameValidation_data();
    }

    void testParseEncryptedFileFromJsonRejectsUnsafeOriginalFilename()
    {
        QFETCH(QString, originalFilename);
        QFETCH(bool, isValid);

        QScopedPointer<FolderMetadata> metadata(new FolderMetadata(_account, "/", FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        metadataSetupCompleteSpy.wait();
        QCOMPARE(metadataSetupCompleteSpy.count(), 1);
        QVERIFY(metadata->isValid());

        const auto fileJson = QJsonObject{
            {QStringLiteral("filename"), originalFilename},
            {QStringLiteral("key"), QString::fromUtf8(QByteArrayLiteral("key").toBase64())},
            {QStringLiteral("mimetype"), QStringLiteral("application/octet-stream")},
            {QStringLiteral("nonce"), QString::fromUtf8(QByteArrayLiteral("nonce").toBase64())},
            {QStringLiteral("authenticationTag"), QString::fromUtf8(QByteArrayLiteral("tag").toBase64())},
        };

        const auto parsedEncryptedFile = metadata->parseEncryptedFileFromJson(QStringLiteral("encrypted-name"), fileJson);
        QCOMPARE(!parsedEncryptedFile.originalFilename.isEmpty(), isValid);
        if (isValid) {
            QCOMPARE(parsedEncryptedFile.originalFilename, originalFilename);
        }
    }

    void testAddEncryptedFileRejectsUnsafeOriginalFilename()
    {
        QScopedPointer<FolderMetadata> metadata(new FolderMetadata(_account, "/", FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        metadataSetupCompleteSpy.wait();
        QCOMPARE(metadataSetupCompleteSpy.count(), 1);
        QVERIFY(metadata->isValid());

        FolderMetadata::EncryptedFile encryptedFile;
        encryptedFile.encryptionKey = EncryptionHelper::generateRandom(16);
        encryptedFile.encryptedFilename = EncryptionHelper::generateRandomFilename();
        encryptedFile.originalFilename = QStringLiteral("folder\\file.txt");
        encryptedFile.mimetype = "application/octet-stream";
        encryptedFile.initializationVector = EncryptionHelper::generateRandom(16);

        QVERIFY(!metadata->addEncryptedFile(encryptedFile));
        QVERIFY(metadata->files().isEmpty());
    }

    void testSetupExistingMetadataRejectsUnsafeOriginalFilename()
    {
        QScopedPointer<FolderMetadata> metadata(new FolderMetadata(_account, "/", FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        metadataSetupCompleteSpy.wait();
        QCOMPARE(metadataSetupCompleteSpy.count(), 1);
        QVERIFY(metadata->isValid());

        const auto initialEncryptedMetadata = metadata->encryptedMetadata();
        QVERIFY(!initialEncryptedMetadata.isEmpty());

        const auto encryptedFilename = QStringLiteral("encrypted-name");
        const auto fileJson = QJsonObject{
            {QStringLiteral("filename"), QStringLiteral("folder\\file.txt")},
            {QStringLiteral("key"), QString::fromUtf8(EncryptionHelper::generateRandom(16).toBase64())},
            {QStringLiteral("mimetype"), QStringLiteral("application/octet-stream")},
            {QStringLiteral("nonce"), QString::fromUtf8(EncryptionHelper::generateRandom(16).toBase64())},
            {QStringLiteral("authenticationTag"), QString::fromUtf8(EncryptionHelper::generateRandom(16).toBase64())},
        };

        QJsonArray keyChecksums;
        for (auto it = metadata->_keyChecksums.constBegin(), end = metadata->_keyChecksums.constEnd(); it != end; ++it) {
            keyChecksums.push_back(QJsonValue::fromVariant(*it));
        }

        const auto cipherText = QJsonObject{
            {QStringLiteral("counter"), QJsonValue::fromVariant(metadata->newCounter())},
            {QStringLiteral("files"), QJsonObject{{encryptedFilename, fileJson}}},
            {QStringLiteral("folders"), QJsonObject{}},
            {QStringLiteral("keyChecksums"), keyChecksums},
        };
        const auto cipherTextDoc = QJsonDocument(cipherText);

        QByteArray authenticationTag;
        const auto nonce = EncryptionHelper::generateRandom(16);
        const auto encryptedCipherText = EncryptionHelper::gzipThenEncryptData(metadata->binaryMetadataKeyForEncryption(),
                                                                               cipherTextDoc.toJson(QJsonDocument::Compact),
                                                                               nonce,
                                                                               authenticationTag).toBase64()
            + QByteArrayLiteral("|") + nonce.toBase64();

        auto metadataDoc = QJsonDocument::fromJson(initialEncryptedMetadata);
        auto metaObject = metadataDoc.object();
        auto metadataObject = metaObject[QStringLiteral("metadata")].toObject();
        metadataObject.insert(QStringLiteral("ciphertext"), QString::fromUtf8(encryptedCipherText));
        metadataObject.insert(QStringLiteral("nonce"), QString::fromUtf8(nonce.toBase64()));
        metadataObject.insert(QStringLiteral("authenticationTag"), QString::fromUtf8(authenticationTag.toBase64()));
        metaObject.insert(QStringLiteral("metadata"), metadataObject);
        metadataDoc.setObject(metaObject);

        const auto signature = _account->e2e()->generateSignatureCryptographicMessageSyntax(FolderMetadata::prepareMetadataForSignature(metadataDoc).toBase64()).toBase64();
        QVERIFY(!signature.isEmpty());

        const auto ocsDoc = QJsonDocument(QJsonObject{
            {QStringLiteral("ocs"), QJsonObject{
                {QStringLiteral("data"), QJsonObject{
                    {QStringLiteral("meta-data"), QString::fromUtf8(metadataDoc.toJson(QJsonDocument::Compact))},
                }},
            }},
        });

        QScopedPointer<FolderMetadata> metadataFromJson(new FolderMetadata(_account,
                                                                           "/",
                                                                           ocsDoc.toJson(),
                                                                           RootEncryptedFolderInfo::makeDefault(),
                                                                           signature,
                                                                           FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupExistingCompleteSpy(metadataFromJson.data(), &FolderMetadata::setupComplete);
        metadataSetupExistingCompleteSpy.wait();
        QCOMPARE(metadataSetupExistingCompleteSpy.count(), 1);
        QVERIFY(!metadataFromJson->isValid());
        QVERIFY(metadataFromJson->files().isEmpty());
    }

    void testE2EeFolderMetadataSharing()
    {
        // instantiate empty metadata, add a file, and share with a second user "sharee"
        QScopedPointer<FolderMetadata> metadata(new FolderMetadata(_account, "/", FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        metadataSetupCompleteSpy.wait();
        QCOMPARE(metadataSetupCompleteSpy.count(), 1);
        QVERIFY(metadata->isValid());

        const auto fakeFileName = "fakefile.txt";

        FolderMetadata::EncryptedFile encryptedFile;
        encryptedFile.encryptionKey = EncryptionHelper::generateRandom(16);
        encryptedFile.encryptedFilename = EncryptionHelper::generateRandomFilename();
        encryptedFile.originalFilename = fakeFileName;
        encryptedFile.mimetype = "application/octet-stream";
        encryptedFile.initializationVector = EncryptionHelper::generateRandom(16);
        QVERIFY(metadata->addEncryptedFile(encryptedFile));

        QVERIFY(metadata->addUser(_secondAccount->davUser(), _secondAccount->e2e()->getCertificate(), FolderMetadata::CertificateType::SoftwareNextcloudCertificate));

        QVERIFY(metadata->removeUser(_secondAccount->davUser()));

        QVERIFY(metadata->addUser(_secondAccount->davUser(), _secondAccount->e2e()->getCertificate(), FolderMetadata::CertificateType::SoftwareNextcloudCertificate));

        const auto encryptedMetadata = metadata->encryptedMetadata();
        QVERIFY(!encryptedMetadata.isEmpty());

        const auto signature = metadata->metadataSignature();
        QVERIFY(!signature.isEmpty());

        const auto metaDataDoc = QJsonDocument::fromJson(encryptedMetadata);
        const auto folderUsers = metaDataDoc["users"].toArray();
        QVERIFY(!folderUsers.isEmpty());

        // make sure metadata setup was a success and we can parse and decrypt it with a second account "sharee"
        auto isShareeUserPresentAndCanDecrypt = false;
        for (auto it = folderUsers.constBegin(); it != folderUsers.constEnd(); ++it) {
            const auto folderUserObject = it->toObject();
            const auto userId = folderUserObject.value("userId").toString();

            if (userId != _secondAccount->davUser()) {
                continue;
            }

            const auto certificatePem = folderUserObject.value("certificate").toString().toUtf8();
            const auto certificate = QSslCertificate{certificatePem};
            const auto encryptedMetadataKey = QByteArray::fromBase64(folderUserObject.value("encryptedMetadataKey").toString().toUtf8());

            if (!encryptedMetadataKey.isEmpty()) {
                const auto decryptedMetadataKey = metadata->decryptDataWithPrivateKey(encryptedMetadataKey, _account->e2e()->certificateSha256Fingerprint());
                if (decryptedMetadataKey.isEmpty()) {
                    break;
                }

                const auto metadataObj = metaDataDoc.object()["metadata"].toObject();

                const auto cipherTextEncrypted = metadataObj["ciphertext"].toString().toLocal8Bit();

                // for compatibility, the format is "cipheredpart|initializationVector", so we need to extract the "cipheredpart"
                const auto cipherTextPartExtracted = cipherTextEncrypted.split('|').at(0);

                const auto nonce = QByteArray::fromBase64(metadataObj["nonce"].toString().toLocal8Bit());

                const auto cipherTextDecrypted =
                    EncryptionHelper::decryptThenUnGzipData(decryptedMetadataKey, QByteArray::fromBase64(cipherTextPartExtracted), nonce);
                if (cipherTextDecrypted.isEmpty()) {
                    break;
                }

                const auto cipherTextDocument = QJsonDocument::fromJson(cipherTextDecrypted);
                const auto files = cipherTextDocument.object()["files"].toObject();

                if (files.isEmpty()) {
                    break;
                }

                const auto parsedEncryptedFile = metadata->parseEncryptedFileFromJson(files.keys().first(), files.value(files.keys().first()));

                QCOMPARE(parsedEncryptedFile.originalFilename, fakeFileName);

                isShareeUserPresentAndCanDecrypt = true;
                break;
            }
        }
        QEXPECT_FAIL("", "to be fixed later or removed entirely", Abort);
        QVERIFY(isShareeUserPresentAndCanDecrypt);

        // now, setup existing metadata for the second user "sharee", add a file, and get encrypted JSON again
        auto encryptedMetadataCopy = encryptedMetadata;
        encryptedMetadataCopy.replace("\"", "\\\"");

        QJsonDocument ocsDoc =
            QJsonDocument::fromJson(QStringLiteral("{\"ocs\": {\"data\": {\"meta-data\": \"%1\"}}}").arg(QString::fromUtf8(encryptedMetadataCopy)).toUtf8());

        QScopedPointer<FolderMetadata> metadataFromJsonForSecondUser(new FolderMetadata(_secondAccount, "/", ocsDoc.toJson(), RootEncryptedFolderInfo::makeDefault(), signature, FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupExistingCompleteSpy(metadataFromJsonForSecondUser.data(), &FolderMetadata::setupComplete);
        metadataSetupExistingCompleteSpy.wait();
        QCOMPARE(metadataSetupExistingCompleteSpy.count(), 1);
        QEXPECT_FAIL("", "to be fixed later or removed entirely", Continue);
        QVERIFY(metadataFromJsonForSecondUser->isValid());

        const auto fakeFileNameFromSecondUser = "fakefileFromSecondUser.txt";
        encryptedFile.encryptionKey = EncryptionHelper::generateRandom(16);
        encryptedFile.encryptedFilename = EncryptionHelper::generateRandomFilename();
        encryptedFile.originalFilename = fakeFileNameFromSecondUser;
        encryptedFile.mimetype = "application/octet-stream";
        encryptedFile.initializationVector = EncryptionHelper::generateRandom(16);
        QVERIFY(metadataFromJsonForSecondUser->addEncryptedFile(encryptedFile));

        auto encryptedMetadataFromSecondUser = metadataFromJsonForSecondUser->encryptedMetadata();
        encryptedMetadataFromSecondUser.replace("\"", "\\\"");

        const auto signatureAfterSecondUserModification = metadataFromJsonForSecondUser->metadataSignature();
        QVERIFY(!signatureAfterSecondUserModification.isEmpty());

        QJsonDocument ocsDocFromSecondUser = QJsonDocument::fromJson(
            QStringLiteral("{\"ocs\": {\"data\": {\"meta-data\": \"%1\"}}}").arg(QString::fromUtf8(encryptedMetadataFromSecondUser)).toUtf8());

        QScopedPointer<FolderMetadata> metadataFromJsonForFirstUserToCheckCrossSharing(new FolderMetadata(_account,
                                                                                                          "/",
                                                                                                          ocsDocFromSecondUser.toJson(),
                                                                                                          RootEncryptedFolderInfo::makeDefault(),
                                                                                                          signatureAfterSecondUserModification,
                                                                                                          FolderMetadata::FolderType::Root));
        QSignalSpy metadataSetupForCrossSharingCompleteSpy(metadataFromJsonForFirstUserToCheckCrossSharing.data(), &FolderMetadata::setupComplete);
        metadataSetupForCrossSharingCompleteSpy.wait();
        QCOMPARE(metadataSetupForCrossSharingCompleteSpy.count(), 1);
        QVERIFY(metadataFromJsonForFirstUserToCheckCrossSharing->isValid());

        // now, check if the first user can decrypt metadata and get the file info added by the second user "sharee"
        const auto encryptedMetadataForFirstUserCrossSharing = metadataFromJsonForFirstUserToCheckCrossSharing->encryptedMetadata();
        QVERIFY(!encryptedMetadataForFirstUserCrossSharing.isEmpty());

        const auto metaDataDocForFirstUserCrossSharing = QJsonDocument::fromJson(encryptedMetadataForFirstUserCrossSharing);
        const auto folderUsersForFirstUserCrossSharing = metaDataDocForFirstUserCrossSharing["users"].toArray();
        QVERIFY(!folderUsers.isEmpty());

        // make sure metadata setup was a success and we can parse and decrypt it with a second account "sharee"
        auto isFirstUserPresentAndCanDecrypt = false;
        for (auto it = folderUsersForFirstUserCrossSharing.constBegin(); it != folderUsersForFirstUserCrossSharing.constEnd(); ++it) {
            const auto folderUserObject = it->toObject();
            const auto userId = folderUserObject.value("userId").toString();

            if (userId != _secondAccount->davUser()) {
                continue;
            }

            const auto certificatePem = folderUserObject.value("certificate").toString().toUtf8();
            const auto certificate = QSslCertificate{certificatePem};
            const auto encryptedMetadataKey = QByteArray::fromBase64(folderUserObject.value("encryptedMetadataKey").toString().toUtf8());

            if (!encryptedMetadataKey.isEmpty()) {
                const auto decryptedMetadataKey = metadata->decryptDataWithPrivateKey(encryptedMetadataKey, _account->e2e()->certificateSha256Fingerprint());
                if (decryptedMetadataKey.isEmpty()) {
                    break;
                }

                const auto metadataObj = metaDataDocForFirstUserCrossSharing.object()["metadata"].toObject();

                const auto cipherTextEncrypted = metadataObj["ciphertext"].toString().toLocal8Bit();

                // for compatibility, the format is "cipheredpart|initializationVector", so we need to extract the "cipheredpart"
                const auto cipherTextPartExtracted = cipherTextEncrypted.split('|').at(0);

                const auto nonce = QByteArray::fromBase64(metadataObj["nonce"].toString().toLocal8Bit());

                const auto cipherTextDecrypted =
                    EncryptionHelper::decryptThenUnGzipData(decryptedMetadataKey, QByteArray::fromBase64(cipherTextPartExtracted), nonce);
                if (cipherTextDecrypted.isEmpty()) {
                    break;
                }

                const auto cipherTextDocument = QJsonDocument::fromJson(cipherTextDecrypted);
                const auto files = cipherTextDocument.object()["files"].toObject();

                if (files.isEmpty()) {
                    break;
                }

                FolderMetadata::EncryptedFile foundFile;
                for (auto it = files.constBegin(), end = files.constEnd(); it != end; ++it) {
                    const auto parsedEncryptedFile = metadata->parseEncryptedFileFromJson(it.key(), it.value());
                    if (!parsedEncryptedFile.originalFilename.isEmpty() && parsedEncryptedFile.originalFilename == fakeFileNameFromSecondUser) {
                        foundFile = parsedEncryptedFile;
                    }
                }
                QCOMPARE(foundFile.originalFilename, fakeFileNameFromSecondUser);

                isFirstUserPresentAndCanDecrypt = true;
                break;
            }
        }
        QVERIFY(isFirstUserPresentAndCanDecrypt);
    }

    void testMetadataUploadFailure_data()
    {
        QTest::addColumn<Refusal>("refusal");
        QTest::addColumn<bool>("borrowToken");

        QTest::newRow("lock refused") << Refusal::Lock << false;
        QTest::newRow("upload refused") << Refusal::Upload << false;
        QTest::newRow("upload and unlock refused") << Refusal::UploadAndUnlock << false;
        QTest::newRow("lost upload reply") << Refusal::LostUploadReply << false;
        QTest::newRow("parent owns lock") << Refusal::Upload << true;
    }

    void testMetadataUploadFailure()
    {
        QFETCH(Refusal, refusal);
        QFETCH(bool, borrowToken);

        QList<QUrl> unlockRequests;
        auto fakeFolder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(fakeFolder));
        QVERIFY(mockMetadataRequests(fakeFolder, refusal, unlockRequests));

        auto metadata = QSharedPointer<FolderMetadata>::create(fakeFolder.account(), u"/"_s, FolderMetadata::FolderType::Root);
        QSignalSpy metadataSetupCompleteSpy(metadata.data(), &FolderMetadata::setupComplete);
        QVERIFY(metadataSetupCompleteSpy.wait());
        QVERIFY(metadata->isValid());

        EncryptedFolderMetadataHandler handler(fakeFolder.account(), u"enc"_s, u"/"_s, &fakeFolder.syncJournal(), u"enc"_s);
        handler.setPrefetchedMetadataAndId(metadata, "123");
        QSignalSpy uploadFinishedSpy(&handler, &EncryptedFolderMetadataHandler::uploadFinished);
        QSignalSpy fetchFinishedSpy(&handler, &EncryptedFolderMetadataHandler::fetchFinished);

        if (borrowToken) {
            handler.setFolderToken("parent-token");
        }
        handler.uploadMetadata(EncryptedFolderMetadataHandler::UploadMode::KeepLock);

        QVERIFY(uploadFinishedSpy.wait());
        QCOMPARE(uploadFinishedSpy.size(), 1);
        QCOMPARE(uploadFinishedSpy.first().first().toInt(), refusal == Refusal::LostUploadReply ? HttpErrorCodeNone : httpTooManyRequests);
        QVERIFY(fetchFinishedSpy.isEmpty());
        QCOMPARE(handler.isFolderLocked(), refusal == Refusal::UploadAndUnlock);
        QCOMPARE(unlockRequests.size(), refusal != Refusal::Lock && !borrowToken ? 1 : 0);
        if (!unlockRequests.isEmpty()) {
            QCOMPARE(QUrlQuery(unlockRequests.constFirst()).queryItemValue(u"abort"_s), u"true"_s);
        }
    }

    void testEncryptedUploadServerRefusal_data()
    {
        QTest::addColumn<QString>("path");
        QTest::addColumn<bool>("isDirectory");
        QTest::addColumn<Refusal>("refusal");

        QTest::newRow("file lock refused") << u"enc/new.txt"_s << false << Refusal::Lock;
        QTest::newRow("file metadata refused") << u"enc/new.txt"_s << false << Refusal::Upload;
        QTest::newRow("mkdir lock refused") << u"enc/new"_s << true << Refusal::Lock;
        QTest::newRow("mkdir metadata refused") << u"enc/new"_s << true << Refusal::Upload;
        QTest::newRow("file drop fetch refused") << u"enc"_s << true << Refusal::Fetch;
        QTest::newRow("file drop lock refused") << u"enc"_s << true << Refusal::Lock;
        QTest::newRow("file drop metadata refused") << u"enc"_s << true << Refusal::Upload;
    }

    void testEncryptedUploadServerRefusal()
    {
        QFETCH(QString, path);
        QFETCH(bool, isDirectory);
        QFETCH(Refusal, refusal);

        QList<QUrl> unlockRequests;
        auto fakeFolder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(fakeFolder));
        QVERIFY(mockMetadataRequests(fakeFolder, refusal, unlockRequests));

        auto item = SyncFileItemPtr::create();
        item->_file = path;
        item->_type = isDirectory ? ItemTypeDirectory : ItemTypeFile;
        item->_isFileDropDetected = path == u"enc"_s;
        if (item->_isFileDropDetected) {
            item->_instruction = CSYNC_INSTRUCTION_UPDATE_METADATA;
        } else {
            item->_direction = SyncFileItem::Up;
            item->_instruction = CSYNC_INSTRUCTION_NEW;
            if (isDirectory) {
                fakeFolder.localModifier().mkdir(path);
            } else {
                fakeFolder.localModifier().insert(path);
            }
        }

        item->_modtime = FileSystem::getModTime(fakeFolder.localPath() + path);
        QSet<QString> bulkUploadBlackList;
        OwncloudPropagator propagator(fakeFolder.account(), fakeFolder.localPath(), u"/"_s, &fakeFolder.syncJournal(), bulkUploadBlackList);
        QSignalSpy finishedSpy(&propagator, &OwncloudPropagator::finished);
        propagator.start({item});

        QVERIFY(finishedSpy.wait());
        QCOMPARE(finishedSpy.size(), 1);
        QCOMPARE(finishedSpy.first().first().value<SyncFileItem::Status>(), SyncFileItem::NormalError);
        QCOMPARE(item->_status, SyncFileItem::NormalError);
        QCOMPARE(item->_httpErrorCode, httpTooManyRequests);
        const auto entry = fakeFolder.syncJournal().errorBlacklistEntry(path);
        QVERIFY(entry.isValid());
        QVERIFY(entry._ignoreDuration > 0);
        QVERIFY(!propagator._anotherSyncNeeded);
        QCOMPARE(unlockRequests.size(), refusal == Refusal::Upload ? 1 : 0);
    }

    void testSuccessfulMetadataRetry()
    {
        QList<QUrl> unlockRequests;
        auto fakeFolder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(fakeFolder));
        QVERIFY(mockMetadataRequests(fakeFolder, Refusal::None, unlockRequests));

        SyncJournalErrorBlacklistRecord entry;
        entry._file = u"enc"_s;
        entry._lastTryModtime = FileSystem::getModTime(fakeFolder.localPath() + entry._file);
        entry._lastTryTime = QDateTime::currentSecsSinceEpoch();
        fakeFolder.syncJournal().setErrorBlacklistEntry(entry);
        QVERIFY(fakeFolder.syncJournal().errorBlacklistEntry(entry._file).isValid());

        QSet<QString> bulkUploadBlackList;
        OwncloudPropagator propagator(fakeFolder.account(), fakeFolder.localPath(), u"/"_s, &fakeFolder.syncJournal(), bulkUploadBlackList);
        auto item = SyncFileItemPtr::create();
        item->_file = entry._file;
        item->_hasBlacklistEntry = true;
        UpdateE2eeFolderMetadataJob job(&propagator, item, entry._file);
        QSignalSpy finishedSpy(&job, &PropagatorJob::finished);
        QVERIFY(job.scheduleSelfOrChild());

        QVERIFY(finishedSpy.wait());
        QCOMPARE(item->_status, SyncFileItem::Success);
        QVERIFY(propagator._anotherSyncNeeded);
        QVERIFY(!fakeFolder.syncJournal().errorBlacklistEntry(entry._file).isValid());
        QCOMPARE(unlockRequests.size(), 1);
        QVERIFY(!QUrlQuery(unlockRequests.constFirst()).hasQueryItem(u"abort"_s));
    }

    void testItemErrorStatus_data()
    {
        QTest::addColumn<int>("code");
        QTest::addColumn<SyncFileItem::Status>("expectedStatus");
        QTest::addColumn<int>("expectedHttpCode");

        QTest::newRow("bad request") << HttpErrorCodeBadRequest << SyncFileItem::NormalError << HttpErrorCodeBadRequest;
        QTest::newRow("too many requests") << httpTooManyRequests << SyncFileItem::NormalError << httpTooManyRequests;
        QTest::newRow("locked") << 423 << SyncFileItem::NormalError << 423;
        QTest::newRow("server error") << 500 << SyncFileItem::NormalError << 500;
        QTest::newRow("no reply") << HttpErrorCodeNone << SyncFileItem::FatalError << HttpErrorCodeNone;
        QTest::newRow("local failure") << -1 << SyncFileItem::FatalError << HttpErrorCodeNone;
        QTest::newRow("out of range") << ((std::numeric_limits<quint16>::max)() + 1) << SyncFileItem::FatalError << HttpErrorCodeNone;
    }

    void testItemErrorStatus()
    {
        QFETCH(int, code);
        QFETCH(SyncFileItem::Status, expectedStatus);
        QFETCH(int, expectedHttpCode);

        SyncFileItem item;
        EncryptedFolderMetadataHandler::setItemError(item, code);
        QCOMPARE(item._status, expectedStatus);
        QCOMPARE(item._httpErrorCode, expectedHttpCode);
    }

    void testUpdateMetadataJobWithoutRootFolderRecord()
    {
        auto fakeFolder = FakeFolder{FileInfo{}};
        enableEndToEndEncryption(fakeFolder);

        QSet<QString> bulkUploadBlackList;
        OwncloudPropagator propagator(fakeFolder.account(), fakeFolder.localPath(), u"/"_s, &fakeFolder.syncJournal(), bulkUploadBlackList);
        auto item = SyncFileItemPtr::create();
        item->_file = u"enc"_s;
        UpdateE2eeFolderMetadataJob job(&propagator, item, u"enc"_s);
        QSignalSpy finishedSpy(&job, &PropagatorJob::finished);

        QVERIFY(job.scheduleSelfOrChild());

        QCOMPARE(finishedSpy.size(), 1);
        QCOMPARE(finishedSpy.first().first().value<SyncFileItem::Status>(), SyncFileItem::NormalError);
        QCOMPARE(item->_status, SyncFileItem::NormalError);
        QVERIFY(!item->_errorString.isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestClientSideEncryptionV2)
#include "testclientsideencryptionv2.moc"
