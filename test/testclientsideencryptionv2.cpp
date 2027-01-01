/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "clientsideencryption.h"
#include "encryptedfoldermetadatahandler.h"
#include "filesystem.h"
#include "foldermetadata.h"
#include "networkjobs.h"
#include "owncloudpropagator.h"
#include "syncenginetestutils.h"
#include <QUrlQuery>
#include <QtTest>

#include <limits>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{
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
    const QVariantMap _e2eeCapabilities{{u"end-to-end-encryption"_s, QVariantMap{{u"enabled"_s, true}, {u"api-version"_s, u"2.0"_s}}}};

    struct MetadataReplies {
        int fetch = HttpErrorCodeNotFound;
        int lock = HttpErrorCodeSuccess;
        int upload = HttpErrorCodeSuccess;
        int unlock = HttpErrorCodeSuccess;
        QByteArray parentToken{};
        QJsonDocument metadata{};
        QByteArray signature{};
        QList<QUrl> unlockRequests{};
    };

    bool setupEncryptedFolder(FakeFolder &folder, MetadataReplies &replies)
    {
        folder.account()->setCapabilities(_e2eeCapabilities);
        folder.account()->e2e()->setCertificate(_account->e2e()->getCertificate());
        folder.account()->e2e()->setPrivateKey(_account->e2e()->getPrivateKey());
        folder.remoteModifier().mkdir(u"enc"_s);
        SyncJournalFileRecord record;
        if (!folder.syncOnce() || !folder.syncJournal().getFileRecord(u"enc"_s, &record) || !record.isValid()) {
            return false;
        }
        record._e2eEncryptionStatus = SyncJournalFileRecord::EncryptionStatus::EncryptedMigratedV2_0;
        QFile lockReply(u"fake2eelocksucceeded.json"_s);
        if (!folder.syncJournal().setFileRecord(record) || !lockReply.open(QFile::ReadOnly)) {
            return false;
        }
        folder.setServerOverride([this, &replies, token = lockReply.readAll()](auto op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
            const auto path = req.url().path();
            if (!path.contains(u"/ocs/v2.php/apps/end_to_end_encryption/api/v2/"_s)) {
                return nullptr;
            }
            const auto reply = [&](int status, const QByteArray &body = "{}") -> QNetworkReply * {
                if (status != HttpErrorCodeSuccess) {
                    return new FakeErrorReply(op, req, this, status);
                }
                return new FakePayloadReply(op, req, body, this);
            };
            if (path.contains(u"/meta-data/"_s) && op == QNetworkAccessManager::GetOperation) {
                if (replies.fetch != HttpErrorCodeSuccess) {
                    return reply(replies.fetch);
                }
                const auto response = new FakeJsonReply(op, req, this, HttpErrorCodeSuccess, replies.metadata);
                response->setRawHeader("X-NC-E2EE-SIGNATURE", replies.signature);
                return response;
            }
            if (path.contains(u"/meta-data/"_s) && (op == QNetworkAccessManager::PostOperation || op == QNetworkAccessManager::PutOperation)) {
                return reply(replies.upload);
            }
            if (path.contains(u"/lock/"_s) && op == QNetworkAccessManager::PostOperation) {
                return reply(replies.lock, token);
            }
            if (path.contains(u"/lock/"_s) && op == QNetworkAccessManager::DeleteOperation) {
                replies.unlockRequests.append(req.url());
                return reply(replies.unlock);
            }
            return nullptr;
        });
        return true;
    }

    static SyncFileItemPtr fileDropItem()
    {
        auto item = SyncFileItemPtr::create();
        item->_file = u"enc"_s;
        item->_originalFile = item->_file;
        item->_type = ItemTypeDirectory;
        item->_isFileDropDetected = true;
        item->_instruction = CSYNC_INSTRUCTION_UPDATE_METADATA;
        return item;
    }

    static void checkPropagation(FakeFolder &folder, const SyncFileItemPtr &item, SyncFileItem::Status expected)
    {
        item->_modtime = FileSystem::getModTime(folder.localPath() + item->_file);
        QSet<QString> bulkUploadBlackList;
        OwncloudPropagator propagator(folder.account(), folder.localPath(), u"/"_s, &folder.syncJournal(), bulkUploadBlackList);
        QSignalSpy finished(&propagator, &OwncloudPropagator::finished);
        const QSignalSpy completed(&propagator, &OwncloudPropagator::itemCompleted);
        propagator.start({item});
        QVERIFY(finished.wait());
        QCOMPARE(finished.size(), 1);
        QCOMPARE(finished.first().first().value<SyncFileItem::Status>(), expected);
        QCOMPARE(completed.size(), 1);
        QCOMPARE(item->_status, expected);
        QCOMPARE(propagator._anotherSyncNeeded, expected == SyncFileItem::Success);
    }

    static void checkUnlock(const MetadataReplies &replies)
    {
        const auto fetchFailed = replies.fetch != HttpErrorCodeNotFound && replies.fetch != HttpErrorCodeSuccess;
        if (fetchFailed || replies.lock != HttpErrorCodeSuccess || !replies.parentToken.isEmpty()) {
            QVERIFY(replies.unlockRequests.isEmpty());
            return;
        }
        QCOMPARE(replies.unlockRequests.size(), 1);
        const auto query = QUrlQuery(replies.unlockRequests.constFirst());
        if (replies.upload == HttpErrorCodeSuccess) {
            QVERIFY(!query.hasQueryItem(u"abort"_s));
        } else {
            QCOMPARE(query.queryItemValue(u"abort"_s), u"true"_s);
        }
    }

    static SyncFileItemPtr uploadItem(FakeFolder &folder, const QString &path, const bool isDirectory)
    {
        if (path == u"enc"_s) {
            return fileDropItem();
        }
        if (isDirectory) {
            folder.localModifier().mkdir(path);
        } else {
            folder.localModifier().insert(path);
        }
        const auto item = SyncFileItemPtr::create();
        item->_file = path;
        item->_type = isDirectory ? ItemTypeDirectory : ItemTypeFile;
        item->_direction = SyncFileItem::Up;
        item->_instruction = CSYNC_INSTRUCTION_NEW;
        return item;
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);

        const QUrl fakeUrl("http://example.de");

        {
            _account = Account::create();
            _fakeQnam.reset(new FakeQNAM({}));
            const auto cred = new FakeCredentials{_fakeQnam.data()};
            cred->setUserName("test");
            _account->setCredentials(cred);
            _account->setUrl(fakeUrl);
            _account->setCapabilities(_e2eeCapabilities);
        }
        {
            // make a second fake account so we can share metadata to it later
            _secondAccount = Account::create();
            _fakeQnam.reset(new FakeQNAM({}));
            const auto credSecond = new FakeCredentials{_fakeQnam.data()};
            credSecond->setUserName("sharee");
            _secondAccount->setCredentials(credSecond);
            _secondAccount->setUrl(fakeUrl);
            _secondAccount->setCapabilities(_e2eeCapabilities);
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
        QTest::addColumn<MetadataReplies>("replies");

        QTest::newRow("lock refused") << MetadataReplies{.lock = httpTooManyRequests};
        QTest::newRow("upload refused") << MetadataReplies{.upload = httpTooManyRequests};
        QTest::newRow("upload and unlock refused") << MetadataReplies{.upload = httpTooManyRequests, .unlock = 500};
        QTest::newRow("lost upload reply") << MetadataReplies{.upload = HttpErrorCodeNone};
        QTest::newRow("parent owns lock") << MetadataReplies{.upload = httpTooManyRequests, .parentToken = "parent-token"};
    }

    void testMetadataUploadFailure()
    {
        QFETCH(MetadataReplies, replies);
        auto fakeFolder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(fakeFolder, replies));

        EncryptedFolderMetadataHandler handler(fakeFolder.account(), u"enc"_s, u"/"_s, &fakeFolder.syncJournal(), u"enc"_s);
        QSignalSpy fetchFinishedSpy(&handler, &EncryptedFolderMetadataHandler::fetchFinished);
        handler.fetchMetadata(EncryptedFolderMetadataHandler::FetchMode::AllowEmptyMetadata);
        QVERIFY(fetchFinishedSpy.wait());
        QCOMPARE(fetchFinishedSpy.takeFirst().first().toInt(), HttpErrorCodeSuccess);

        QSignalSpy uploadFinishedSpy(&handler, &EncryptedFolderMetadataHandler::uploadFinished);
        handler.setFolderToken(replies.parentToken);
        handler.uploadMetadata(EncryptedFolderMetadataHandler::UploadMode::KeepLock);

        QVERIFY(uploadFinishedSpy.wait());
        QCOMPARE(uploadFinishedSpy.size(), 1);
        const auto expectedCode = replies.lock == HttpErrorCodeSuccess ? replies.upload : replies.lock;
        QCOMPARE(uploadFinishedSpy.first().first().toInt(), expectedCode);
        QVERIFY(fetchFinishedSpy.isEmpty());
        QCOMPARE(handler.isFolderLocked(), replies.unlock != HttpErrorCodeSuccess);
        checkUnlock(replies);
    }

    void testEncryptedUploadServerRefusal_data()
    {
        QTest::addColumn<QString>("path");
        QTest::addColumn<bool>("isDirectory");
        QTest::addColumn<MetadataReplies>("replies");
        QTest::addColumn<int>("expectedCode");

        const auto lockRefused = MetadataReplies{.lock = httpTooManyRequests};
        const auto uploadRefused = MetadataReplies{.upload = httpTooManyRequests};
        QTest::newRow("file metadata fetch refused") << u"enc/new.txt"_s << false << MetadataReplies{.fetch = httpTooManyRequests} << httpTooManyRequests;
        QTest::newRow("file lock refused") << u"enc/new.txt"_s << false << lockRefused << httpTooManyRequests;
        QTest::newRow("file metadata refused") << u"enc/new.txt"_s << false << uploadRefused << httpTooManyRequests;
        QTest::newRow("mkdir lock refused") << u"enc/new"_s << true << lockRefused << httpTooManyRequests;
        QTest::newRow("mkdir metadata refused") << u"enc/new"_s << true << uploadRefused << httpTooManyRequests;
        const auto fileDrop = [](const char *name, const MetadataReplies &replies, int expectedCode) {
            QTest::newRow(name) << u"enc"_s << true << replies << expectedCode;
        };
        fileDrop("file drop fetch refused", {.fetch = httpTooManyRequests}, httpTooManyRequests);
        fileDrop("file drop lock refused", lockRefused, httpTooManyRequests);
        fileDrop("file drop metadata refused", uploadRefused, httpTooManyRequests);
        fileDrop("file drop unlock refused", {.unlock = httpTooManyRequests}, httpTooManyRequests);
        fileDrop("bad request", {.lock = HttpErrorCodeBadRequest}, HttpErrorCodeBadRequest);
        fileDrop("locked", {.lock = 423}, 423);
        fileDrop("server error", {.lock = 500}, 500);
        fileDrop("no reply", {.lock = HttpErrorCodeNone}, HttpErrorCodeNone);
        fileDrop("negative status", {.lock = -1}, HttpErrorCodeNone);
        fileDrop("out of range", {.lock = (std::numeric_limits<quint16>::max)() + 1}, HttpErrorCodeNone);
    }

    void testEncryptedUploadServerRefusal()
    {
        QFETCH(const QString, path);
        QFETCH(const bool, isDirectory);
        QFETCH(MetadataReplies, replies);
        QFETCH(const int, expectedCode);
        auto folder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(folder, replies));

        const auto item = uploadItem(folder, path, isDirectory);
        const auto refused = expectedCode != HttpErrorCodeNone;
        checkPropagation(folder, item, refused ? SyncFileItem::NormalError : SyncFileItem::FatalError);
        QCOMPARE(item->_httpErrorCode, expectedCode);
        if (item->_isFileDropDetected) {
            QCOMPARE(item->_instruction, CSYNC_INSTRUCTION_ERROR);
        }
        const auto entry = folder.syncJournal().errorBlacklistEntry(path);
        QCOMPARE(entry.isValid(), refused);
        if (refused) {
            QVERIFY(entry._ignoreDuration > 0);
        }
        QVERIFY(folder.currentRemoteState().children.value(u"enc"_s).children.isEmpty());
        checkUnlock(replies);
    }

    void testRefusedDeleteKeepsRemoteFile_data()
    {
        QTest::addColumn<QString>("path");
        QTest::newRow("file") << u"enc/file.txt"_s;
        QTest::newRow("encrypted root") << u"enc"_s;
    }

    void testRefusedDeleteKeepsRemoteFile()
    {
        QFETCH(const QString, path);
        auto replies = MetadataReplies{.fetch = HttpErrorCodeSuccess, .upload = httpTooManyRequests};
        auto folder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(folder, replies));

        FolderMetadata metadata(folder.account(), u"/"_s, FolderMetadata::FolderType::Root);
        QSignalSpy ready(&metadata, &FolderMetadata::setupComplete);
        QVERIFY(ready.wait());
        QVERIFY(metadata.isValid());
        const auto file = FolderMetadata::EncryptedFile{.encryptionKey = EncryptionHelper::generateRandom(16),
                                                        .mimetype = "application/octet-stream",
                                                        .initializationVector = EncryptionHelper::generateRandom(16),
                                                        .authenticationTag = EncryptionHelper::generateRandom(16),
                                                        .encryptedFilename = EncryptionHelper::generateRandomFilename(),
                                                        .originalFilename = u"file.txt"_s};
        QVERIFY(metadata.addEncryptedFile(file));
        const auto data = QJsonObject{{u"meta-data"_s, QString::fromUtf8(metadata.encryptedMetadata())}};
        replies.metadata = QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, data}}}});
        replies.signature = metadata.metadataSignature();

        const auto remotePath = u"enc/%1"_s.arg(file.encryptedFilename);
        folder.remoteModifier().insert(remotePath);
        SyncJournalFileRecord record;
        record._path = "enc/file.txt";
        record._type = ItemTypeFile;
        record._e2eMangledName = remotePath.toUtf8();
        QVERIFY(folder.syncJournal().setFileRecord(record));
        QVERIFY(folder.syncJournal().getFileRecord(path, &record) && record.isValid());
        const auto item = SyncFileItem::fromSyncJournalFileRecord(record);
        item->_originalFile = path;
        item->_instruction = CSYNC_INSTRUCTION_REMOVE;
        item->_direction = SyncFileItem::Up;

        checkPropagation(folder, item, SyncFileItem::NormalError);
        QCOMPARE(item->_httpErrorCode, httpTooManyRequests);
        QVERIFY(folder.currentRemoteState().find(remotePath));
        checkUnlock(replies);
    }

    void testRefusedMoveIntoEncryptedFolderKeepsSource()
    {
        auto initial = FileInfo{};
        initial.mkdir(u"source"_s);
        initial.insert(u"source/file.txt"_s);
        auto replies = MetadataReplies{.upload = httpTooManyRequests};
        auto folder = FakeFolder{initial};
        QVERIFY(setupEncryptedFolder(folder, replies));
        folder.localModifier().rename(u"source"_s, u"enc/moved"_s);

        const ItemCompletedSpy completed(folder);
        QVERIFY(!folder.syncOnce());
        QCOMPARE(completed.findItem(u"enc/moved"_s)->_httpErrorCode, httpTooManyRequests);
        QCOMPARE(replies.unlockRequests.size(), 1);
        QVERIFY(folder.currentRemoteState().find(u"source/file.txt"_s));
        QVERIFY(folder.currentLocalState().find(u"enc/moved/file.txt"_s));
    }

    void testSuccessfulMetadataRetry()
    {
        auto replies = MetadataReplies{.lock = httpTooManyRequests};
        auto folder = FakeFolder{FileInfo{}};
        QVERIFY(setupEncryptedFolder(folder, replies));
        checkPropagation(folder, fileDropItem(), SyncFileItem::NormalError);
        QVERIFY(folder.syncJournal().errorBlacklistEntry(u"enc"_s).isValid());

        replies.lock = HttpErrorCodeSuccess;
        const auto retry = fileDropItem();
        retry->_hasBlacklistEntry = true;
        checkPropagation(folder, retry, SyncFileItem::Success);
        QVERIFY(!folder.syncJournal().errorBlacklistEntry(u"enc"_s).isValid());
        checkUnlock(replies);
    }

    void testUpdateMetadataJobWithoutRootFolderRecord()
    {
        auto fakeFolder = FakeFolder{FileInfo{}};
        const auto item = fileDropItem();
        checkPropagation(fakeFolder, item, SyncFileItem::NormalError);
        QVERIFY(!item->_errorString.isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestClientSideEncryptionV2)
#include "testclientsideencryptionv2.moc"
