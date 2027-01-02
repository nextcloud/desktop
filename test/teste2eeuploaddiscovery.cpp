/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "clientsideencryption.h"
#include "foldermetadata.h"
#include "networkjobs.h"
#include "owncloudpropagator.h"
#include "syncenginetestutils.h"

#include <QJsonDocument>
#include <QJsonObject>
#include <QUrlQuery>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestE2eeUploadDiscovery : public QObject
{
    Q_OBJECT

    std::unique_ptr<FakeFolder> _folder;
    QSslCertificate _certificate;
    QByteArray _privateKey;
    const QByteArray _token = QByteArray("0123456789abcdef").repeated(4);

    void setApiVersion(double version)
    {
        _folder->account()->setCapabilities(
            {{u"end-to-end-encryption"_s, QVariantMap{{u"enabled"_s, true}, {u"api-version"_s, QString::number(version, 'f', 1)}}}});
    }

    [[nodiscard]] FakeJsonReply *ocsReply(QNetworkAccessManager::Operation op, const QNetworkRequest &request, const QJsonObject &data) const
    {
        const auto body = QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, data}}}});
        return new FakeJsonReply(op, request, _folder->networkAccessManager(), HttpErrorCodeSuccess, body);
    }

    [[nodiscard]] QNetworkReply *metadataReply(const QNetworkRequest &request, const QByteArray &metadata, const QByteArray &signature) const
    {
        const auto reply = ocsReply(QNetworkAccessManager::GetOperation, request, {{u"meta-data"_s, QString::fromUtf8(metadata)}});
        reply->setRawHeader("X-NC-E2EE-SIGNATURE", signature);
        return reply;
    }

    bool prepareEncryptedFolder(SyncJournalFileRecord &parent, SyncJournalFileRecord &file)
    {
        _folder->localModifier().remove(u"A/a2"_s);
        _folder->remoteModifier().remove(u"A/a2"_s);
        auto &journal = _folder->syncJournal();
        if (!_folder->syncOnce() || !journal.getFileRecord(u"A"_s, &parent) || !parent.isValid()) {
            return false;
        }
        parent._e2eEncryptionStatus = SyncJournalFileRecord::EncryptionStatus::EncryptedMigratedV2_0;
        return journal.setFileRecord(parent) && journal.getFileRecord(u"A/a1"_s, &file) && file.isValid();
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        auto certFile = QFile(u"e2etestsfakecert.pem"_s);
        QVERIFY(certFile.open(QIODevice::ReadOnly));
        _certificate = QSslCertificate(certFile.readAll());
        QVERIFY(!_certificate.isNull());
        auto keyFile = QFile(u"e2etestsfakecertprivatekey.pem"_s);
        QVERIFY(keyFile.open(QIODevice::ReadOnly));
        _privateKey = keyFile.readAll();
        QVERIFY(!_privateKey.isEmpty());
    }

    void init()
    {
        _folder = std::make_unique<FakeFolder>(FileInfo::A12_B12_C12_S12());
        _folder->account()->e2e()->setCertificate(_certificate);
        _folder->account()->e2e()->setPrivateKey(_privateKey);
        QVERIFY(QMetaObject::invokeMethod(_folder->account()->e2e(), "setMnemonic", Qt::DirectConnection, Q_ARG(QString, u"test mnemonic"_s)));
        setApiVersion(2.0);
    }

    void cleanup()
    {
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        _folder.reset();
    }

    void testUploadUnlockSchedulesDiscovery_data()
    {
        QTest::addColumn<int>("unlockStatus");
        QTest::addColumn<bool>("tokenAvailable");
        QTest::newRow("committed") << 200 << true;
        QTest::newRow("rejected") << 403 << true;
        QTest::newRow("no-token") << 200 << false;
    }

    void testUploadUnlockSchedulesDiscovery()
    {
        QFETCH(int, unlockStatus);
        QFETCH(bool, tokenAvailable);
        const auto committed = unlockStatus == 200 && tokenAvailable;
        auto parent = SyncJournalFileRecord{};
        auto record = SyncJournalFileRecord{};
        QVERIFY(prepareEncryptedFolder(parent, record));
        const auto item = SyncFileItem::fromSyncJournalFileRecord(record);
        item->_instruction = CSyncEnums::CSYNC_INSTRUCTION_SYNC;
        item->_direction = SyncFileItem::Up;
        auto lockRequests = 0;
        auto unlockRequests = 0;
        auto fileUploads = 0;
        auto fileDownloads = 0;
        auto unlockSignal = std::unique_ptr<QSignalSpy>{};
        auto metadata = QByteArray{};
        auto signature = QByteArray{};
        auto encryptedPath = QString{};
        auto encryptedSize = qint64{};
        const auto committedId = QByteArray("99999999oc1x2y3z4w");
        auto bulkUploadBlacklist = QSet<QString>{};
        auto propagator = OwncloudPropagator(_folder->account(), _folder->localPath(), u"/"_s, &_folder->syncJournal(), bulkUploadBlacklist);
        _folder->setServerOverride([&](auto op, const auto &request, QIODevice *data) -> QNetworkReply * {
            const auto path = request.url().path();
            if (path.contains(u"/meta-data/"_s)) {
                if (op == QNetworkAccessManager::GetOperation) {
                    if (metadata.isEmpty()) {
                        return new FakeErrorReply(op, request, _folder->networkAccessManager(), 404);
                    }
                    return metadataReply(request, metadata, signature);
                }
                if (!data->isOpen()) {
                    data->open(QIODevice::ReadOnly);
                }
                data->seek(0);
                metadata = QUrlQuery(QString::fromUtf8(data->peek(data->bytesAvailable()))).queryItemValue(u"metaData"_s, QUrl::FullyDecoded).toUtf8();
                signature = request.rawHeader("X-NC-E2EE-SIGNATURE");
                return new FakeJsonReply(op, request, _folder->networkAccessManager(), 200);
            }
            if (path.contains(u"/lock/"_s)) {
                if (op == QNetworkAccessManager::DeleteOperation) {
                    ++unlockRequests;
                    if (unlockStatus == 200) {
                        _folder->remoteModifier().remove(u"A/a1"_s);
                        _folder->remoteModifier().insert(encryptedPath, encryptedSize);
                        const auto remote = _folder->remoteModifier().find(encryptedPath);
                        remote->fileId = committedId;
                        remote->etag = "staged-etag";
                        remote->lastModified = Utility::qDateTimeFromTime_t(record._modtime);
                        _folder->remoteModifier().setE2EE(u"A"_s, true);
                        return new FakeJsonReply(op, request, _folder->networkAccessManager(), 200);
                    }
                    return new FakeErrorReply(op, request, _folder->networkAccessManager(), unlockStatus);
                }
                ++lockRequests;
                return ocsReply(op, request, {{u"e2e-token"_s, QString::fromLatin1(tokenAvailable ? _token : QByteArray{})}});
            }
            if (op == QNetworkAccessManager::PutOperation) {
                ++fileUploads;
                for (const auto *child : propagator.findChildren<QObject *>()) {
                    if (child->inherits("OCC::PropagateUploadEncrypted")) {
                        unlockSignal = std::make_unique<QSignalSpy>(child, SIGNAL(folderUnlocked(QByteArray, int)));
                        break;
                    }
                }
                encryptedPath = u"A/"_s + path.section(u'/', -1);
                encryptedSize = data->readAll().size();
                const auto reply = new FakeJsonReply(op, request, _folder->networkAccessManager(), 200);
                reply->setRawHeader("OC-FileID", record._fileId);
                reply->setRawHeader("ETag", "staged-etag");
                reply->setRawHeader("X-OC-MTime", "accepted");
                return reply;
            }
            if (op == QNetworkAccessManager::GetOperation && path.contains(u"/remote.php/dav/files/"_s)) {
                ++fileDownloads;
                return new FakeErrorReply(op, request, _folder->networkAccessManager(), 500);
            }
            return nullptr;
        });
        propagator.setSyncOptions(_folder->syncEngine().syncOptions());
        auto finished = QSignalSpy(&propagator, &OwncloudPropagator::finished);
        propagator.start(SyncFileItemVector{item});
        QTRY_COMPARE(finished.size(), 1);
        QCOMPARE(lockRequests, 1);
        QCOMPARE(fileUploads, 1);
        QCOMPARE(unlockRequests, tokenAvailable ? 1 : 0);
        QVERIFY(unlockSignal && unlockSignal->isValid());
        QCOMPARE(unlockSignal->size(), 1);
        QCOMPARE(unlockSignal->first().at(1).toInt(), unlockStatus);
        QCOMPARE(propagator._anotherSyncNeeded, committed);
        auto result = SyncJournalFileRecord{};
        QVERIFY(_folder->syncJournal().getFileRecord(u"A"_s, &result));
        QCOMPARE(result._etag, committed ? QByteArray("_invalid_") : parent._etag);
        if (committed) {
            QVERIFY(!metadata.isEmpty());
            QVERIFY(!signature.isEmpty());
            const auto before = _folder->currentLocalState();
            QVERIFY(_folder->syncOnce());
            QCOMPARE(fileUploads, 1);
            QCOMPARE(fileDownloads, 0);
            QCOMPARE(_folder->currentLocalState(), before);
            auto refreshed = SyncJournalFileRecord{};
            QVERIFY(_folder->syncJournal().getFileRecord(u"A/a1"_s, &refreshed));
            QCOMPARE(refreshed._fileId, committedId);
            QVERIFY(refreshed.isValid());
        }
    }

    void testRefusedDeleteKeepsRemoteFile_data()
    {
        QTest::addColumn<bool>("removeFolder");
        QTest::newRow("file") << false;
        QTest::newRow("encrypted root") << true;
    }

    void testRefusedDeleteKeepsRemoteFile()
    {
        QFETCH(const bool, removeFolder);
        SyncJournalFileRecord parent;
        SyncJournalFileRecord record;
        QVERIFY(prepareEncryptedFolder(parent, record));

        FolderMetadata metadata(_folder->account(), u"/"_s, FolderMetadata::FolderType::Root);
        QSignalSpy ready(&metadata, &FolderMetadata::setupComplete);
        QVERIFY(ready.wait() && metadata.isValid());
        const auto file = FolderMetadata::EncryptedFile{.encryptionKey = EncryptionHelper::generateRandom(16),
                                                        .mimetype = "application/octet-stream",
                                                        .initializationVector = EncryptionHelper::generateRandom(16),
                                                        .authenticationTag = EncryptionHelper::generateRandom(16),
                                                        .encryptedFilename = EncryptionHelper::generateRandomFilename(),
                                                        .originalFilename = u"a1"_s};
        QVERIFY(metadata.addEncryptedFile(file));
        const auto remotePath = u"A/%1"_s.arg(file.encryptedFilename);
        _folder->remoteModifier().rename(record.path(), remotePath);
        record._e2eMangledName = remotePath.toUtf8();
        QVERIFY(_folder->syncJournal().setFileRecord(record));
        const auto item = SyncFileItem::fromSyncJournalFileRecord(removeFolder ? parent : record);
        item->_originalFile = item->_file;
        item->_instruction = CSYNC_INSTRUCTION_REMOVE;
        item->_direction = SyncFileItem::Up;
        _folder->localModifier().remove(item->_file);

        checkRefusedDelete(item, metadata);
        QVERIFY(_folder->currentRemoteState().find(remotePath));
    }

private:
    void checkRefusedDelete(const SyncFileItemPtr &item, FolderMetadata &metadata)
    {
        const auto body = metadata.encryptedMetadata();
        const auto signature = metadata.metadataSignature();
        constexpr auto rateLimited = 429;
        auto rollback = false;
        _folder->setServerOverride([&](auto op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            const auto path = request.url().path();
            if (path.contains(u"/meta-data/"_s) && op == QNetworkAccessManager::GetOperation) {
                return metadataReply(request, body, signature);
            }
            if (path.contains(u"/lock/"_s) && op == QNetworkAccessManager::PostOperation) {
                return ocsReply(op, request, {{u"e2e-token"_s, QString::fromLatin1(_token)}});
            }
            if (path.contains(u"/meta-data/"_s) && op == QNetworkAccessManager::PutOperation) {
                return new FakeErrorReply(op, request, _folder->networkAccessManager(), rateLimited);
            }
            if (path.contains(u"/lock/"_s) && op == QNetworkAccessManager::DeleteOperation) {
                rollback = QUrlQuery(request.url()).queryItemValue(u"abort"_s) == u"true"_s;
                return new FakeJsonReply(op, request, _folder->networkAccessManager(), HttpErrorCodeSuccess);
            }
            return nullptr;
        });

        QSet<QString> blacklist;
        OwncloudPropagator propagator(_folder->account(), _folder->localPath(), u"/"_s, &_folder->syncJournal(), blacklist);
        QSignalSpy finished(&propagator, &OwncloudPropagator::finished);
        propagator.start({item});
        const auto completed = finished.wait();
        _folder->setServerOverride({});
        QVERIFY(completed);
        QCOMPARE(item->_status, SyncFileItem::NormalError);
        QCOMPARE(item->_httpErrorCode, rateLimited);
        QVERIFY(rollback);
    }
};

QTEST_GUILESS_MAIN(TestE2eeUploadDiscovery)
#include "teste2eeuploaddiscovery.moc"
