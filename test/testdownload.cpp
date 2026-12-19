/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2019 ownCloud GmbH
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>
#include "syncenginetestutils.h"
#include <syncengine.h>
#include <owncloudpropagator.h>

using namespace OCC;
using namespace Qt::StringLiterals;

static constexpr qint64 stopAfter = 3'123'668;

/* A FakeGetReply that sends max 'fakeSize' bytes, but whose ContentLength has the correct size */
class BrokenFakeGetReply : public FakeGetReply
{
    Q_OBJECT
public:
    using FakeGetReply::FakeGetReply;
    int fakeSize = stopAfter;

    [[nodiscard]] qint64 bytesAvailable() const override
    {
        if (aborted) {
            return 0;
        }
        return std::min(size, fakeSize) + QIODevice::bytesAvailable(); // NOLINT: This is intended to simulate the brokenness
    }

    qint64 readData(char *data, qint64 maxlen) override
    {
        qint64 len = std::min(qint64{ fakeSize }, maxlen);
        std::fill_n(data, len, payload);
        size -= len;
        fakeSize -= len;
        return len;
    }
};

/* A GET reply whose bytes depend on their offset in the file, so a byte written at the wrong
 * offset shows up in the content. It honours "Range: bytes=N-" with a 206 and, when cutAfter
 * is not negative, sends only that many bytes before failing with RemoteHostClosedError, like a
 * server or proxy that closes the connection in the middle of the body. */
class CutOffGetReply : public FakeReply
{
    Q_OBJECT
public:
    CutOffGetReply(const FileInfo &fileInfo, QNetworkAccessManager::Operation op, const QNetworkRequest &request, qint64 cutAfter, QObject *parent)
        : FakeReply{parent}
        , _fileInfo(fileInfo)
    {
        setRequest(request);
        setUrl(request.url());
        setOperation(op);
        open(QIODevice::ReadOnly);

        const auto range = request.rawHeader("Range");
        if (range.startsWith("bytes=")) {
            _start = range.mid(6, range.indexOf('-') - 6).toLongLong();
        }
        _pos = _start;
        _end = cutAfter < 0 ? _fileInfo.size : std::min(_fileInfo.size, _start + cutAfter);
        QMetaObject::invokeMethod(this, &CutOffGetReply::respond, Qt::QueuedConnection);
    }

    static char byteAt(qint64 offset)
    {
        return static_cast<char>(offset % 251);
    }

    static QByteArray content(qint64 size)
    {
        QByteArray data(size, Qt::Uninitialized);
        for (qint64 i = 0; i < size; ++i) {
            data[i] = byteAt(i);
        }
        return data;
    }

    Q_INVOKABLE void respond()
    {
        setHeader(QNetworkRequest::ContentLengthHeader, _fileInfo.size - _start);
        if (_start > 0) {
            setAttribute(QNetworkRequest::HttpStatusCodeAttribute, 206);
            setRawHeader("Content-Range",
                         "bytes " + QByteArray::number(_start) + '-' + QByteArray::number(_fileInfo.size - 1) + '/' + QByteArray::number(_fileInfo.size));
        } else {
            setAttribute(QNetworkRequest::HttpStatusCodeAttribute, 200);
        }
        setRawHeader("OC-ETag", _fileInfo.etag);
        setRawHeader("ETag", _fileInfo.etag);
        setRawHeader("OC-FileId", _fileInfo.fileId);
        Q_EMIT metaDataChanged();
        if (bytesAvailable()) {
            Q_EMIT readyRead();
        }
        if (_end < _fileInfo.size) {
            setError(RemoteHostClosedError, QStringLiteral("Connection closed"));
        }
        setFinished(true);
        Q_EMIT finished();
    }

    void abort() override
    {
        setError(OperationCanceledError, QStringLiteral("Operation Canceled"));
        _aborted = true;
    }

    [[nodiscard]] qint64 bytesAvailable() const override
    {
        return _aborted ? 0 : _end - _pos + QIODevice::bytesAvailable();
    }

    qint64 readData(char *data, qint64 maxlen) override
    {
        const auto len = std::min(maxlen, _end - _pos);
        for (qint64 i = 0; i < len; ++i) {
            data[i] = byteAt(_pos + i);
        }
        _pos += len;
        return len;
    }

private:
    const FileInfo &_fileInfo;
    qint64 _start = 0;
    qint64 _pos = 0;
    qint64 _end = 0;
    bool _aborted = false;
};

/* Returns the offset of the first byte of the local file that differs from CutOffGetReply's
 * content, or -1 when the file is complete and correct. */
qint64 firstWrongByte(const QString &path, qint64 size)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        return 0;
    }
    const auto local = file.readAll();
    const auto expected = CutOffGetReply::content(size);
    const auto common = std::min(local.size(), expected.size());
    for (qint64 i = 0; i < common; ++i) {
        if (local[i] != expected[i]) {
            return i;
        }
    }
    return local.size() == expected.size() ? -1 : common;
}

SyncFileItemPtr getItem(const QSignalSpy &spy, const QString &path)
{
    for (const QList<QVariant> &args : spy) {
        auto item = args[0].value<SyncFileItemPtr>();
        if (item->destination() == path) {
            return item;
        }
    }
    return {};
}

// SHA1 content checksum of a FakeFolder file filled with 'C'
constexpr auto contentCSha1Checksum = "SHA1:56900fb1d337cf7237ff766276b9c1e8ce507427";
constexpr auto syncTimeout = std::chrono::seconds(10);

/* Turns "A/a1" into a conflict whose local content matches the server checksum but whose
 * server mtime differs, so propagation only applies the server mtime to the local file. */
void makeA1ConflictWithMatchingChecksum(FakeFolder &fakeFolder)
{
    const auto serverMtime = QDateTime::fromSecsSinceEpoch(QDateTime::currentSecsSinceEpoch());
    fakeFolder.localModifier().setContents("A/a1", 'C');
    fakeFolder.localModifier().setModTime("A/a1", serverMtime.addDays(-1));
    fakeFolder.remoteModifier().setContents("A/a1", 'C');
    fakeFolder.remoteModifier().setModTime("A/a1", serverMtime);
    fakeFolder.remoteModifier().find("A/a1")->checksums = contentCSha1Checksum;
}

/* Runs one sync and aborts it if it has not finished within syncTimeout.
 * Returns whether the sync finished on its own. */
bool syncFinishesInTime(FakeFolder &fakeFolder)
{
    bool timedOut = false;
    QTimer watchdog;
    watchdog.setSingleShot(true);
    QObject::connect(&watchdog, &QTimer::timeout, &fakeFolder.syncEngine(), [&] {
        timedOut = true;
        fakeFolder.syncEngine().abort();
    });
    watchdog.start(syncTimeout);
    fakeFolder.syncOnce();
    return !timedOut;
}

class TestDownload : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testResume()
    {
        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };
        fakeFolder.syncEngine().setIgnoreHiddenFiles(true);
        QSignalSpy completeSpy(&fakeFolder.syncEngine(), &OCC::SyncEngine::itemCompleted);
        auto size = 30 * 1000 * 1000;
        fakeFolder.remoteModifier().insert("A/a0", size);

        // First, download only the first 3 MB of the file
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith("A/a0")) {
                return new BrokenFakeGetReply(fakeFolder.remoteModifier(), op, request, this);
            }
            return nullptr;
        });

        QVERIFY(!fakeFolder.syncOnce()); // The sync must fail because not all the file was downloaded
        QCOMPARE(getItem(completeSpy, "A/a0")->_status, SyncFileItem::SoftError);
        QCOMPARE(getItem(completeSpy, "A/a0")->_errorString, QStringLiteral("The file could not be downloaded completely."));
        QVERIFY(fakeFolder.syncEngine().isAnotherSyncNeeded());

        // Now, we need to restart, this time, it should resume.
        QByteArray ranges;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith("A/a0")) {
                ranges = request.rawHeader("Range");
            }
            return nullptr;
        });
        QVERIFY(fakeFolder.syncOnce()); // now this succeeds
        QCOMPARE(ranges, QByteArray("bytes=" + QByteArray::number(stopAfter) + "-"));
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

    void testRetryAfterRemoteHostClosedRestartsTheBody()
    {
        // A GET cut off mid-body is sent once more, and that reply starts at the same offset
        // again. When the retry is cut off too, the next sync resumes from the temporary file,
        // which must hold only the retry's bytes, each at its own offset.
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.syncEngine().setIgnoreHiddenFiles(true);
        constexpr qint64 size = 1'000'000;
        constexpr qint64 firstCut = 300'001;
        constexpr qint64 retryCut = 200'003;
        fakeFolder.remoteModifier().insert("A/cut", size);
        const auto &remoteFile = *fakeFolder.remoteModifier().find("A/cut");

        QList<QByteArray> ranges;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith("A/cut")) {
                ranges.append(request.rawHeader("Range"));
                const auto cutAfter = ranges.size() == 1 ? firstCut : ranges.size() == 2 ? retryCut : -1;
                return new CutOffGetReply(remoteFile, op, request, cutAfter, this);
            }
            return nullptr;
        });

        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(ranges, (QList<QByteArray>{QByteArray(), QByteArray()}));

        fakeFolder.syncJournal().wipeErrorBlacklist();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(ranges.size(), 3);
        QCOMPARE(ranges.last(), QByteArray("bytes=" + QByteArray::number(retryCut) + "-"));
        QCOMPARE(firstWrongByte(fakeFolder.localPath() + "A/cut", size), -1);
    }

    void testRetryAfterRemoteHostClosedDoesNotSaveAnErrorBody()
    {
        // When the retry of a GET cut off mid-body gets an error page instead of the file,
        // the page must not end up in the temporary file the next sync resumes from.
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.syncEngine().setIgnoreHiddenFiles(true);
        constexpr qint64 size = 1'000'000;
        constexpr qint64 firstCut = 300'001;
        fakeFolder.remoteModifier().insert("A/cut", size);
        const auto &remoteFile = *fakeFolder.remoteModifier().find("A/cut");

        QList<QByteArray> ranges;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith("A/cut")) {
                ranges.append(request.rawHeader("Range"));
                if (ranges.size() == 2) {
                    return new FakeErrorReply(op, request, this, 502, "<html><body>502 Bad Gateway</body></html>");
                }
                return new CutOffGetReply(remoteFile, op, request, ranges.size() == 1 ? firstCut : -1, this);
            }
            return nullptr;
        });

        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(ranges.size(), 2);

        fakeFolder.syncJournal().wipeErrorBlacklist();
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(ranges.size(), 3);
        QCOMPARE(ranges.last(), QByteArray("bytes=" + QByteArray::number(firstCut) + "-"));
        QCOMPARE(firstWrongByte(fakeFolder.localPath() + "A/cut", size), -1);
    }

    void testErrorMessage () {
        // This test's main goal is to test that the error string from the server is shown in the UI

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.syncEngine().setIgnoreHiddenFiles(true);
        QSignalSpy completeSpy(&fakeFolder.syncEngine(), &OCC::SyncEngine::itemCompleted);
        auto size = 3'500'000;
        fakeFolder.remoteModifier().insert("A/broken", size);

        QByteArray serverMessage = "The file was not downloaded because the tests wants so!";

        // First, download only the first 3 MB of the file
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith("A/broken")) {
                return new FakeErrorReply(op, request, this, 400,
                    "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                    "<d:error xmlns:d=\"DAV:\" xmlns:s=\"http://sabredav.org/ns\">\n"
                    "<s:exception>Sabre\\DAV\\Exception\\Forbidden</s:exception>\n"
                    "<s:message>"+serverMessage+"</s:message>\n"
                    "</d:error>");
            }
            return nullptr;
        });

        bool timedOut = false;
        QTimer::singleShot(10000, &fakeFolder.syncEngine(), [&]() { timedOut = true; fakeFolder.syncEngine().abort(); });
        QVERIFY(!fakeFolder.syncOnce());  // Fail because A/broken
        QVERIFY(!timedOut);
        QCOMPARE(getItem(completeSpy, "A/broken")->_status, SyncFileItem::NormalError);
        QVERIFY(getItem(completeSpy, "A/broken")->_errorString.contains(serverMessage));
    }

    void serverMaintenence() {
        // Server in maintenance must abort the sync.

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.remoteModifier().insert("A/broken");
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation) {
                return new FakeErrorReply(op, request, this, 503,
                    "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                    "<d:error xmlns:d=\"DAV:\" xmlns:s=\"http://sabredav.org/ns\">\n"
                    "<s:exception>Sabre\\DAV\\Exception\\ServiceUnavailable</s:exception>\n"
                    "<s:message>System in maintenance mode.</s:message>\n"
                    "</d:error>");
            }
            return nullptr;
        });

        QSignalSpy completeSpy(&fakeFolder.syncEngine(), &SyncEngine::itemCompleted);
        QVERIFY(!fakeFolder.syncOnce()); // Fail because A/broken
        // FatalError means the sync was aborted, which is what we want
        QCOMPARE(getItem(completeSpy, "A/broken")->_status, SyncFileItem::FatalError);
        QVERIFY(getItem(completeSpy, "A/broken")->_errorString.contains("System in maintenance mode"));
    }

    void testMoveFailsInAConflict() {
#ifdef Q_OS_WIN
        QSKIP("Not run on windows because permission on directory does not do what is expected");
#endif
        // Test for https://github.com/owncloud/client/issues/7015
        // We want to test the case in which the renaming of the original to the conflict file succeeds,
        // but renaming the temporary file fails.
        // This tests uses the fact that a "touchedFile" notification will be sent at the right moment.
        // Note that there will be first a notification on the file and the conflict file before.

        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };
        fakeFolder.syncEngine().setIgnoreHiddenFiles(true);
        fakeFolder.remoteModifier().setContents("A/a1", 'A');
        fakeFolder.localModifier().setContents("A/a1", 'B');

        bool propConnected = false;
        QString conflictFile;
        auto transProgress = connect(&fakeFolder.syncEngine(), &SyncEngine::transmissionProgress,
                                     [&](const ProgressInfo &pi) {
            auto propagator = fakeFolder.syncEngine().getPropagator();
            if (pi.status() != ProgressInfo::Propagation || propConnected || !propagator) {
                return;
            }
            propConnected = true;
            connect(propagator.data(), &OwncloudPropagator::touchedFile, [&](const QString &s) {
                if (s.contains("conflicted copy")) {
                    QCOMPARE(conflictFile, QString());
                    conflictFile = s;
                    return;
                }
                if (!conflictFile.isEmpty()) {
                    // Check that the temporary file is still there
                    QCOMPARE(QDir(fakeFolder.localPath() + "A/").entryList({"*.~*"}, QDir::Files | QDir::Hidden).count(), 1);
                    // Set the permission to read only on the folder, so the rename of the temporary file will fail
                    QFile(fakeFolder.localPath() + "A/").setPermissions(QFile::Permissions(0x5555));
                }
            });
        });

        QVERIFY(!fakeFolder.syncOnce()); // The sync must fail because the rename failed
        QVERIFY(!conflictFile.isEmpty());

        // restore permissions
        QFile(fakeFolder.localPath() + "A/").setPermissions(QFile::Permissions(0x7777));

        QObject::disconnect(transProgress);
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation) {
                QTest::qFail("There shouldn't be any download", __FILE__, __LINE__);
            }
            return nullptr;
        });
        QVERIFY(fakeFolder.syncOnce());

        // The a1 file is still tere and have the right content
        QVERIFY(fakeFolder.currentRemoteState().find("A/a1"));
        QCOMPARE(fakeFolder.currentRemoteState().find("A/a1")->contentChar, 'A');

        QVERIFY(QFile::remove(conflictFile)); // So the comparison succeeds;
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

    void testHttp2Resend() {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.remoteModifier().insert("A/resendme", 300);

        QByteArray serverMessage = "An unexpected error occurred. Please try syncing again or contact your server administrator if the issue continues.";
        int resendActual = 0;
        int resendExpected = 2;

        // First, download only the first 3 MB of the file
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::GetOperation && request.url().path().endsWith("A/resendme") && resendActual < resendExpected) {
                auto errorReply = new FakeErrorReply(op, request, this, 400, "ignore this body");
                errorReply->setError(QNetworkReply::ContentReSendError, serverMessage);
                errorReply->setAttribute(QNetworkRequest::Http2WasUsedAttribute, true);
                errorReply->setAttribute(QNetworkRequest::HttpStatusCodeAttribute, QVariant());
                resendActual += 1;
                return errorReply;
            }
            return nullptr;
        });

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        QCOMPARE(resendActual, 2);

        fakeFolder.remoteModifier().appendByte("A/resendme");
        resendActual = 0;
        resendExpected = 10;

        QSignalSpy completeSpy(&fakeFolder.syncEngine(), &OCC::SyncEngine::itemCompleted);
        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(resendActual, 4); // the 4th fails because it only resends 3 times
        QCOMPARE(getItem(completeSpy, "A/resendme")->_status, SyncFileItem::NormalError);
        QVERIFY(getItem(completeSpy, "A/resendme")->_errorString.contains(serverMessage));
    }

    void testConflictChecksumMatchWithVanishedLocalFile()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        makeA1ConflictWithMatchingChecksum(fakeFolder);
        const auto expectedServerState = fakeFolder.currentRemoteState();

        // Remove the local file right after the server mtime was applied to it,
        // so its mtime cannot be read back.
        const auto removeA1WhenTouched = connect(&fakeFolder.syncEngine(), &SyncEngine::started, this, [&fakeFolder] {
            connect(fakeFolder.syncEngine().getPropagator().data(), &OwncloudPropagator::touchedFile, [](const QString &fileName) {
                if (fileName.endsWith(QStringLiteral("/A/a1"))) {
                    QVERIFY(QFile::remove(fileName));
                }
            });
        });

        QSignalSpy completeSpy(&fakeFolder.syncEngine(), &SyncEngine::itemCompleted);
        QVERIFY(syncFinishesInTime(fakeFolder));
        disconnect(removeA1WhenTouched);
        const auto a1Item = getItem(completeSpy, "A/a1");
        QVERIFY(a1Item);
        QCOMPARE(a1Item->_status, SyncFileItem::SoftError);
        QVERIFY(fakeFolder.syncEngine().isAnotherSyncNeeded());

        // The next sync downloads the vanished file again
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentRemoteState(), expectedServerState);
        QCOMPARE(fakeFolder.currentLocalState(), expectedServerState);
    }

    void testConflictChecksumMatchWithInvalidServerModtime()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        makeA1ConflictWithMatchingChecksum(fakeFolder);

        auto fileDownloadRequested = false;
        fakeFolder.setServerOverride(
            [&fileDownloadRequested](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
                if (operation == QNetworkAccessManager::GetOperation && getFilePathFromUrl(request.url()) == "A/a1"_L1) {
                    fileDownloadRequested = true;
                }
                return nullptr;
            });

        // Discovery already rejects invalid server mtimes, so invalidate it right before propagation
        connect(&fakeFolder.syncEngine(), &SyncEngine::aboutToPropagate, [](SyncFileItemVector &items) {
            for (const auto &item : items) {
                if (item->_file == QStringLiteral("A/a1")) {
                    item->_modtime = 0;
                }
            }
        });

        QSignalSpy completeSpy(&fakeFolder.syncEngine(), &SyncEngine::itemCompleted);
        QVERIFY(syncFinishesInTime(fakeFolder));
        const auto a1Item = getItem(completeSpy, "A/a1");
        QVERIFY(a1Item);
        QCOMPARE(a1Item->_status, SyncFileItem::NormalError);
        QVERIFY(a1Item->_errorString.contains("invalid modified time"));
        QVERIFY(!fileDownloadRequested);
    }
};

QTEST_GUILESS_MAIN(TestDownload)
#include "testdownload.moc"
