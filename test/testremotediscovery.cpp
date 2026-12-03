/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud, Inc.
 * SPDX-License-Identifier: CC0-1.0
 * 
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "syncenginetestutils.h"
#include <QXmlStreamWriter>
#include <QtTest>
#include <localdiscoverytracker.h>
#include <syncengine.h>

using namespace OCC;
using namespace Qt::StringLiterals;

struct FakeBrokenXmlPropfindReply : FakePropfindReply {
    FakeBrokenXmlPropfindReply(FileInfo &remoteRootFileInfo, QNetworkAccessManager::Operation op,
                               const QNetworkRequest &request, QObject *parent)
        : FakePropfindReply(remoteRootFileInfo, op, request, parent) {
        QVERIFY(payload.size() > 50);
        // turncate the XML
        payload.chop(20);
    }
};

struct MissingPermissionsPropfindReply : FakePropfindReply {
    MissingPermissionsPropfindReply(FileInfo &remoteRootFileInfo, QNetworkAccessManager::Operation op,
                               const QNetworkRequest &request, QObject *parent)
        : FakePropfindReply(remoteRootFileInfo, op, request, parent) {
        // If the propfind contains a single file without permissions, this is a server error
        const char toRemove[] = "<oc:permissions>GRDNVCKW</oc:permissions>";
        auto pos = payload.indexOf(toRemove, payload.size()/2);
        QVERIFY(pos > 0);
        payload.remove(pos, sizeof(toRemove) - 1);
    }
};

// Reply that queues its own deletion so it fires inside LsColJob::finished()'s processEvents().
struct FakePropfindReplyWithPendingDeletion : FakePropfindReply {
    FakePropfindReplyWithPendingDeletion(FileInfo &remoteRootFileInfo, QNetworkAccessManager::Operation op,
                                         const QNetworkRequest &request, QObject *parent)
        : FakePropfindReply(remoteRootFileInfo, op, request, parent)
    {
        // respond() is queued before this timer, so it fires first; the deletion fires
        // inside LsColJob::finished()'s processEvents() call.
        QTimer::singleShot(0, this, &QObject::deleteLater);
    }
};


enum ErrorKind : int {
    // Lower code are corresponding to HTML error code
    InvalidXML = 1000,
    Timeout,
};

Q_DECLARE_METATYPE(ErrorCategory)

class TestRemoteDiscovery : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        AbstractNetworkJob::enableTimeout = true;

        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testRemoteDiscoveryError_data()
    {
        qRegisterMetaType<ErrorCategory>();
        QTest::addColumn<int>("errorKind");
        QTest::addColumn<QString>("expectedErrorString");
        QTest::addColumn<bool>("syncSucceeds");

        const auto itemErrorMessage = "An unexpected error occurred. Please try syncing again or contact your server administrator if the issue continues.";

        QTest::newRow("400") << 400 << QStringLiteral("We couldn’t process your request. Please try syncing again later. If this keeps happening, contact your server administrator for help.") << false;
        QTest::newRow("401") << 401 << QStringLiteral("You need to sign in to continue. If you have trouble with your credentials, please reach out to your server administrator.") << false;
        QTest::newRow("403") << 403 << QStringLiteral("You don’t have access to this resource. If you think this is a mistake, please contact your server administrator.") << true;
        QTest::newRow("404") << 404 << QStringLiteral("We couldn’t find what you were looking for. It might have been moved or deleted. If you need help, contact your server administrator.") << true;
        QTest::newRow("407") << 407 << QStringLiteral("It seems you are using a proxy that required authentication. Please check your proxy settings and credentials. If you need help, contact your server administrator.") << true;
        QTest::newRow("408") << 408 << QStringLiteral("The request is taking longer than usual. Please try syncing again. If it still doesn’t work, reach out to your server administrator.") << true;
        QTest::newRow("409") << 409 << QStringLiteral("Server files changed while you were working. Please try syncing again. Contact your server administrator if the issue persists.") << true;
        QTest::newRow("410") << 410 << QStringLiteral("This folder or file isn’t available anymore. If you need assistance, please contact your server administrator.") << true;
        QTest::newRow("412") << 412 << QStringLiteral("The request could not be completed because some required conditions were not met. Please try syncing again later. If you need assistance, please contact your server administrator.") << true;
        QTest::newRow("413") << 413 << QStringLiteral("The file is too big to upload. You might need to choose a smaller file or contact your server administrator for assistance.") << true;
        QTest::newRow("414") << 414 << QStringLiteral("The address used to make the request is too long for the server to handle. Please try shortening the information you’re sending or contact your server administrator for assistance.") << true;
        QTest::newRow("415") << 415 << QStringLiteral("This file type isn’t supported. Please contact your server administrator for assistance.") << true;
        QTest::newRow("422") << 422 << QStringLiteral("The server couldn’t process your request because some information was incorrect or incomplete. Please try syncing again later, or contact your server administrator for assistance.") << true;
        QTest::newRow("423") << 423 << QStringLiteral("The resource you are trying to access is currently locked and cannot be modified. Please try changing it later, or contact your server administrator for assistance.") << true;
        QTest::newRow("428") << 428 << QStringLiteral("This request could not be completed because it is missing some required conditions. Please try again later, or contact your server administrator for help.") << true;
        QTest::newRow("429") << 429 << QStringLiteral("You made too many requests. Please wait and try again. If you keep seeing this, your server administrator can help.") << true;
        QTest::newRow("500") << 500 << QStringLiteral("Something went wrong on the server. Please try syncing again later, or contact your server administrator if the issue persists.") << true;
        QTest::newRow("502") << 502 << QStringLiteral("We’re having trouble connecting to the server. Please try again soon. If the issue persists, your server administrator can help you.") << true;
        QTest::newRow("503") << 503 << QStringLiteral("The server is busy right now. Please try connecting again in a few minutes or contact your server administrator if it’s urgent.") << true;
        QTest::newRow("504") << 504 << QStringLiteral("It’s taking too long to connect to the server. Please try again later. If you need help, contact your server administrator.") << true;
        QTest::newRow("505") << 505 << QStringLiteral("The server does not support the version of the connection being used. Contact your server administrator for help.") << true;
        QTest::newRow("507") << 507 << QStringLiteral("The server does not have enough space to complete your request. Please check how much quota your user has by contacting your server administrator.") << true;
        QTest::newRow("511") << 511 << QStringLiteral("Your network needs extra authentication. Please check your connection. Contact your server administrator for help if the issue persists.") << true;
        QTest::newRow("513") << 513 << QStringLiteral("You don’t have permission to access this resource. If you believe this is an error, contact your server administrator to ask for assistance.") << true;
        // 200 should be an error since propfind should return 207
        QTest::newRow("200") << 200 << itemErrorMessage << false;
        QTest::newRow("InvalidXML") << +InvalidXML << itemErrorMessage << false;
        QTest::newRow("Timeout") << +Timeout << QStringLiteral("The server took too long to respond. Check your connection and try syncing again. If it still doesn’t work, reach out to your server administrator.") << false;
    }


    // Check what happens when there is an error.
    void testRemoteDiscoveryError()
    {
        QFETCH(int, errorKind);
        QFETCH(QString, expectedErrorString);
        QFETCH(bool, syncSucceeds);

        FakeFolder fakeFolder{ FileInfo::A12_B12_C12_S12() };

        // Do Some change as well
        fakeFolder.localModifier().insert("A/z1");
        fakeFolder.localModifier().insert("B/z1");
        fakeFolder.localModifier().insert("C/z1");
        fakeFolder.remoteModifier().insert("A/z2");
        fakeFolder.remoteModifier().insert("B/z2");
        fakeFolder.remoteModifier().insert("C/z2");

        auto oldLocalState = fakeFolder.currentLocalState();
        auto oldRemoteState = fakeFolder.currentRemoteState();

        QString errorFolder = "dav/files/admin/B";
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *)
                -> QNetworkReply *{
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toString() == "PROPFIND" && req.url().path().endsWith(errorFolder)) {
                if (errorKind == InvalidXML) {
                    return new FakeBrokenXmlPropfindReply(fakeFolder.remoteModifier(), op, req, this);
                } else if (errorKind == Timeout) {
                    return new FakeHangingReply(op, req, this);
                } else if (errorKind < 1000) {
                    return new FakeErrorReply(op, req, this, errorKind);
                }
            }
            return nullptr;
        });

        // So the test that test timeout finishes fast
        QScopedValueRollback<int> setHttpTimeout(AbstractNetworkJob::httpTimeout, errorKind == Timeout ? 1 : 10000);

        ItemCompletedSpy completeSpy(fakeFolder);
        QSignalSpy errorSpy(&fakeFolder.syncEngine(), &SyncEngine::syncError);
        QCOMPARE(fakeFolder.syncOnce(), syncSucceeds);

        // The folder B should not have been sync'ed (and in particular not removed)
        QCOMPARE(oldLocalState.children["B"], fakeFolder.currentLocalState().children["B"]);
        QCOMPARE(oldRemoteState.children["B"], fakeFolder.currentRemoteState().children["B"]);
        if (!syncSucceeds) {
            QCOMPARE(errorSpy.size(), 1);
            QCOMPARE(errorSpy[0][0].toString(), expectedErrorString);
        } else {
            QCOMPARE(completeSpy.findItem("B")->_instruction, CSYNC_INSTRUCTION_IGNORE);
            QVERIFY(completeSpy.findItem("B")->_errorString.contains(expectedErrorString));

            // The other folder should have been sync'ed as the sync just ignored the faulty dir
            QCOMPARE(fakeFolder.currentRemoteState().children["A"], fakeFolder.currentLocalState().children["A"]);
            QCOMPARE(fakeFolder.currentRemoteState().children["C"], fakeFolder.currentLocalState().children["C"]);
            QCOMPARE(completeSpy.findItem("A/z1")->_instruction, CSYNC_INSTRUCTION_NEW);
        }

        //
        // Check the same discovery error on the sync root
        //
        errorFolder = "dav/files/admin/";
        errorSpy.clear();
        QVERIFY(!fakeFolder.syncOnce());
        QCOMPARE(errorSpy.size(), 1);
        QCOMPARE(errorSpy[0][0].toString(), expectedErrorString);
    }

    void testMissingData()
    {
        FakeFolder fakeFolder{ FileInfo() };
        fakeFolder.remoteModifier().insert("good");
        fakeFolder.remoteModifier().insert("noetag");
        fakeFolder.remoteModifier().find("noetag")->etag.clear();
        fakeFolder.remoteModifier().insert("nofileid");
        fakeFolder.remoteModifier().find("nofileid")->fileId.clear();
        fakeFolder.remoteModifier().mkdir("nopermissions");
        fakeFolder.remoteModifier().insert("nopermissions/A");

        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toString() == "PROPFIND" && req.url().path().endsWith("nopermissions")) {
                return new MissingPermissionsPropfindReply(fakeFolder.remoteModifier(), op, req, this);
            }
            return nullptr;
        });

        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(!fakeFolder.syncOnce());

        QCOMPARE(completeSpy.findItem("good")->_instruction, CSYNC_INSTRUCTION_NEW);
        QCOMPARE(completeSpy.findItem("noetag")->_instruction, CSYNC_INSTRUCTION_ERROR);
        QCOMPARE(completeSpy.findItem("nofileid")->_instruction, CSYNC_INSTRUCTION_ERROR);
        QCOMPARE(completeSpy.findItem("nopermissions")->_instruction, CSYNC_INSTRUCTION_NEW);
        QCOMPARE(completeSpy.findItem("nopermissions/A")->_instruction, CSYNC_INSTRUCTION_ERROR);
        QVERIFY(completeSpy.findItem("noetag")->_errorString.contains("File is not accessible on the server"));
        QVERIFY(completeSpy.findItem("nofileid")->_errorString.contains("File is not accessible on the server"));
        QVERIFY(completeSpy.findItem("nopermissions/A")->_errorString.contains("File is not accessible on the server"));
    }

    void testQuotaReportedAsDouble()
    {
        FakeFolder fakeFolder{ FileInfo() };
        fakeFolder.remoteModifier().mkdir("doubleValue");
        fakeFolder.remoteModifier().find("doubleValue")->folderQuota.setBytesAvailableString("2.345E+12");
        fakeFolder.remoteModifier().mkdir("intValue");
        fakeFolder.remoteModifier().find("intValue")->folderQuota.setBytesAvailableString("2345000000000");
        fakeFolder.remoteModifier().mkdir("unlimited");
        fakeFolder.remoteModifier().find("unlimited")->folderQuota.setBytesAvailableString("-3");
        fakeFolder.remoteModifier().mkdir("invalidValue");
        fakeFolder.remoteModifier().find("invalidValue")->folderQuota.setBytesAvailableString("maybe like, 3 GB");

        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());

        int64_t expectedValue = 2345000000000;
        QCOMPARE(completeSpy.findItem("doubleValue")->_folderQuota.bytesAvailable, expectedValue);
        QCOMPARE(completeSpy.findItem("intValue")->_folderQuota.bytesAvailable, expectedValue);
        QCOMPARE(completeSpy.findItem("unlimited")->_folderQuota.bytesAvailable, -3);
        QCOMPARE(completeSpy.findItem("invalidValue")->_folderQuota.bytesAvailable, -1);
    }

    void testRootFileIdReceived_data()
    {
        QTest::addColumn<QByteArray>("instanceId");
        QTest::newRow("digit-leading suffix") << "123xyz"_ba;
        QTest::newRow("empty suffix") << ""_ba;
        QTest::newRow("unverified suffix") << QByteArray{};
    }

    void testRootFileIdReceived()
    {
        QFETCH(QByteArray, instanceId);

        const auto originalDavIdProperty = "<oc:id>603493314oc1x2y3z4w</oc:id>"_ba;
        const auto originalNumericIdProperty = "<oc:fileid>603493314</oc:fileid>"_ba;
        auto davIdProperty = originalDavIdProperty;
        auto numericIdProperty = "<oc:fileid>-1</oc:fileid>"_ba;

        auto remoteState = FileInfo::A12_B12_C12_S12();
        remoteState.fileId = "603493314oc1x2y3z4w"_ba;
        FakeFolder fakeFolder{remoteState, {}, {}, false};
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.attribute(QNetworkRequest::CustomVerbAttribute).toString() != u"PROPFIND"_s || !getFilePathFromUrl(request.url()).isEmpty()) {
                return nullptr;
            }
            const auto reply = new FakePropfindReply(fakeFolder.remoteModifier(), op, request, nullptr);
            reply->payload.replace(originalDavIdProperty, davIdProperty);
            reply->payload.replace(originalNumericIdProperty, numericIdProperty);
            return reply;
        });
        QSignalSpy rootFileIdSpy(&fakeFolder.syncEngine(), &SyncEngine::rootFileIdReceived);

        const auto verifyRootIdentity = [&](qint64 expectedId, const QByteArray &expectedInstanceId) {
            QCOMPARE(rootFileIdSpy.size(), 1);
            const auto arguments = rootFileIdSpy.takeFirst();
            QCOMPARE(arguments.at(0).toLongLong(), expectedId);
            const auto receivedInstanceId = arguments.at(1).toByteArray();
            QCOMPARE(receivedInstanceId, expectedInstanceId);
            QCOMPARE(receivedInstanceId.isNull(), expectedInstanceId.isNull());
        };

        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(rootFileIdSpy.isEmpty());

        numericIdProperty = originalNumericIdProperty;
        davIdProperty = instanceId.isNull() ? "<oc:id>603493315123xyz</oc:id>"_ba : "<oc:id>603493314"_ba + instanceId + "</oc:id>"_ba;
        QVERIFY(fakeFolder.syncOnce());
        verifyRootIdentity(603493314, instanceId);

        davIdProperty = originalDavIdProperty;
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(rootFileIdSpy.isEmpty());

        davIdProperty.clear();
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(rootFileIdSpy.isEmpty());

        numericIdProperty = "<oc:fileid>603493315</oc:fileid>"_ba;
        davIdProperty = "<oc:id>603493315123456</oc:id>"_ba;
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(rootFileIdSpy.isEmpty());
    }

    // Regression: processEvents() inside LsColJob::finished() must not run before reply()
    // is read. A pending deleteLater() draining during processEvents() zeros the QPointer
    // and caused a SIGSEGV at reply()->request().url().path() (address 0x8).
    void testLsColJobDoesNotCrashWhenReplyIsDeletedDuringProcessEvents()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.remoteModifier().mkdir("B/sub");

        const auto errorFolder = QStringLiteral("dav/files/admin/B");
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op,
                                         const QNetworkRequest &req,
                                         QIODevice *) -> QNetworkReply * {
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toString() == QStringLiteral("PROPFIND")
                && req.url().path().endsWith(errorFolder)) {
                return new FakePropfindReplyWithPendingDeletion(fakeFolder.remoteModifier(), op, req, nullptr);
            }
            return nullptr;
        });

        // The sync must complete without crashing. Discovery of B will fail gracefully
        // because finishedWithoutError is still emitted before processEvents() runs.
        QVERIFY(fakeFolder.syncOnce());
        // Items under A and C must have synced normally.
        QVERIFY(fakeFolder.currentLocalState().find("A"));
        QVERIFY(fakeFolder.currentLocalState().find("C"));
    }

    // Verifies normal listing succeeds when the reply stays alive throughout.
    void testLsColJobSucceedsNormally()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        fakeFolder.remoteModifier().insert("A/newfile.txt");

        // Normal sync with no overrides: all PROPFIND replies remain alive.
        QVERIFY(fakeFolder.syncOnce());
        QVERIFY(fakeFolder.currentLocalState().find("A/newfile.txt"));
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

    void testListingRequestForServerVersion_data()
    {
        QTest::addColumn<QString>("version");
        QTest::addColumn<bool>("paginated");

        QTest::newRow("unknown") << QString{} << false;
        QTest::newRow("before-pagination") << u"30.0.0"_s << false;
        QTest::newRow("31-before-cache-fix") << u"31.0.10"_s << false;
        QTest::newRow("31-with-cache-fix") << u"31.0.11"_s << true;
        QTest::newRow("32-before-cache-fix") << u"32.0.1"_s << false;
        QTest::newRow("32-with-cache-fix") << u"32.0.2"_s << true;
        QTest::newRow("newer-release") << u"33.0.0"_s << true;
    }

    void testListingRequestForServerVersion()
    {
        QFETCH(QString, version);
        QFETCH(bool, paginated);

        auto fakeFolder = FakeFolder{FileInfo{}, {}, {}, false};
        fakeFolder.setServerVersion(version);
        auto requests = QList<QNetworkRequest>{};
        fakeFolder.setServerOverride([&](auto operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            requests.append(request);
            return listingReply(operation, request, 0, 1);
        });

        auto owner = QObject{};
        const auto job = QPointer(new LsColJob(fakeFolder.account(), u"listing"_s));
        job->setParent(&owner);
        job->setProperties({"resourcetype"_ba});
        const auto success = QSignalSpy(job, &LsColJob::finishedWithoutError);
        const auto subfolders = QSignalSpy(job, &LsColJob::directoryListingSubfolders);
        job->start();

        QTRY_VERIFY(job.isNull());
        QCOMPARE(success.size(), 1);
        QCOMPARE(subfolders.size(), 1);
        QCOMPARE(requests.size(), 1);
        const auto &request = requests.constFirst();
        QCOMPARE(request.rawHeader("X-NC-Paginate"), paginated ? "true"_ba : QByteArray{});
        QCOMPARE(request.rawHeader("X-NC-Paginate-Count"), paginated ? QByteArray::number(listingPageSize) : QByteArray{});
        QCOMPARE(request.rawHeader("Accept-Encoding"), paginated ? QByteArray{} : "identity"_ba);
        QCOMPARE(request.decompressedSafetyCheckThreshold(), QNetworkRequest{}.decompressedSafetyCheckThreshold());
    }

    void testPaginatedListing_data()
    {
        QTest::addColumn<PageResult>("secondPage");

        QTest::newRow("cached") << PageResult::Cached;
        QTest::newRow("replacement-token") << PageResult::ReplacementToken;
        QTest::newRow("missing-marker") << PageResult::MissingMarker;
        QTest::newRow("paginated-fallback") << PageResult::PaginatedFallback;
        QTest::newRow("short-page") << PageResult::ShortPage;
        QTest::newRow("duplicate-entry") << PageResult::DuplicateEntry;
        QTest::newRow("http-error") << PageResult::HttpError;
    }

    void testPaginatedListing()
    {
        QFETCH(PageResult, secondPage);

        const auto cached = secondPage == PageResult::Cached;
        const auto total = (cached ? 2 * listingPageSize : listingPageSize) + 2;
        const auto snapshotDate = "Mon, 14 Nov 2022 14:29:23 GMT"_ba;
        const auto token = "listing-token"_ba;
        auto fakeFolder = FakeFolder{FileInfo{}, {}, {}, false};
        fakeFolder.setServerVersion(u"33.0.0"_s);

        auto requests = QList<QNetworkRequest>{};
        auto requestBodies = QList<QByteArray>{};
        fakeFolder.setServerOverride([&](auto operation, const QNetworkRequest &request, QIODevice *body) -> QNetworkReply * {
            requests.append(request);
            requestBodies.append(body ? body->peek(body->bytesAvailable()) : QByteArray{});
            if (requests.size() == 1) {
                const auto reply = listingReply(operation, request, 0, listingPageSize);
                reply->setRawHeader("X-NC-Paginate", "true");
                reply->setRawHeader("X-NC-Paginate-Token", token);
                reply->setRawHeader("X-NC-Paginate-Total", QByteArray::number(total));
                reply->setRawHeader("Date", snapshotDate);
                return reply;
            }

            if (requests.size() > 3 || secondPage == PageResult::HttpError) {
                return new FakeErrorReply(operation, request, nullptr, 404);
            }

            if (requests.size() == 3) {
                const auto paginatedFallback = secondPage == PageResult::PaginatedFallback;
                const auto reply = listingReply(operation, request, cached ? 2 * listingPageSize : 0, paginatedFallback ? listingPageSize : total);
                if (cached) {
                    reply->setRawHeader("X-NC-Paginate", "true");
                    reply->setRawHeader("Date", "Mon, 14 Nov 2022 14:29:24 GMT");
                } else if (paginatedFallback) {
                    reply->setRawHeader("X-NC-Paginate", "true");
                    reply->setRawHeader("X-NC-Paginate-Token", token);
                    reply->setRawHeader("X-NC-Paginate-Total", QByteArray::number(total));
                }
                return reply;
            }

            const auto pageEnd = qMin(2 * listingPageSize, total);
            const auto reply = secondPage == PageResult::DuplicateEntry
                ? listingReply(operation, request, 1, 3)
                : listingReply(operation, request, listingPageSize, secondPage == PageResult::ShortPage ? pageEnd - 1 : pageEnd);
            if (secondPage != PageResult::MissingMarker && secondPage != PageResult::PaginatedFallback) {
                reply->setRawHeader("X-NC-Paginate", "true");
            }
            if (secondPage == PageResult::ReplacementToken) {
                reply->setRawHeader("X-NC-Paginate-Token", "replacement-token");
                reply->setRawHeader("X-NC-Paginate-Total", QByteArray::number(total));
            }
            return reply;
        });

        auto owner = QObject{};
        const auto job = QPointer(new LsColJob(fakeFolder.account(), u"listing"_s));
        job->setParent(&owner);
        job->setProperties({"resourcetype"_ba, "http://owncloud.org/ns:fileid"_ba});
        const auto entries = QSignalSpy(job, &LsColJob::directoryListingIterated);
        const auto subfolders = QSignalSpy(job, &LsColJob::directoryListingSubfolders);
        const auto success = QSignalSpy(job, &LsColJob::finishedWithoutError);
        const auto errors = QSignalSpy(job, &LsColJob::finishedWithError);
        auto responseDate = QByteArray{};
        connect(job, &LsColJob::finishedWithoutError, &owner, [&] {
            responseDate = job->responseTimestamp();
        });
        job->start();

        QTRY_VERIFY(job.isNull());

        const auto fallback =
            secondPage == PageResult::ReplacementToken || secondPage == PageResult::MissingMarker || secondPage == PageResult::PaginatedFallback;
        QCOMPARE(requests.size(), cached || fallback ? 3 : 2);
        const auto &firstRequest = requests.at(0);
        QVERIFY(!requestBodies.at(0).isEmpty());
        for (auto index = 0; index < requests.size(); ++index) {
            const auto &request = requests.at(index);
            QCOMPARE(request.url(), firstRequest.url());
            QCOMPARE(request.attribute(QNetworkRequest::CustomVerbAttribute).toString(), u"PROPFIND"_s);
            QCOMPARE(request.rawHeader("Depth"), "1"_ba);
            QCOMPARE(request.decompressedSafetyCheckThreshold(), QNetworkRequest{}.decompressedSafetyCheckThreshold());
            QCOMPARE(requestBodies.at(index), requestBodies.at(0));
        }

        QCOMPARE(firstRequest.rawHeader("X-NC-Paginate"), "true"_ba);
        QCOMPARE(firstRequest.rawHeader("X-NC-Paginate-Count"), QByteArray::number(listingPageSize));
        QVERIFY(!firstRequest.hasRawHeader("X-NC-Paginate-Token"));
        const auto continuations = cached ? 2 : 1;
        for (auto page = 1; page <= continuations; ++page) {
            const auto &continuation = requests.at(page);
            QCOMPARE(continuation.rawHeader("X-NC-Paginate"), "true"_ba);
            QCOMPARE(continuation.rawHeader("X-NC-Paginate-Count"), QByteArray::number(listingPageSize));
            QCOMPARE(continuation.rawHeader("X-NC-Paginate-Token"), token);
            QCOMPARE(continuation.rawHeader("X-NC-Paginate-Offset"), QByteArray::number(page * listingPageSize));
        }

        if (fallback) {
            const auto &retry = requests.constLast();
            QVERIFY(!retry.hasRawHeader("X-NC-Paginate"));
            QVERIFY(!retry.hasRawHeader("X-NC-Paginate-Count"));
            QVERIFY(!retry.hasRawHeader("X-NC-Paginate-Token"));
            QVERIFY(!retry.hasRawHeader("X-NC-Paginate-Offset"));
            QCOMPARE(retry.rawHeader("Accept-Encoding"), "identity"_ba);
        }

        if (secondPage == PageResult::ShortPage || secondPage == PageResult::DuplicateEntry || secondPage == PageResult::HttpError
            || secondPage == PageResult::PaginatedFallback) {
            QCOMPARE(errors.size(), 1);
            QVERIFY(success.isEmpty());
            QVERIFY(subfolders.isEmpty());
            QVERIFY(entries.isEmpty());
            return;
        }

        QVERIFY(errors.isEmpty());
        QCOMPARE(success.size(), 1);
        QCOMPARE(subfolders.size(), 1);
        QCOMPARE(entries.size(), total);
        const auto path = firstRequest.url().path();
        auto expectedSubfolders = QStringList{path + u'/', listingEntryPath(path, listingPageSize) + u'/'};
        if (cached) {
            expectedSubfolders.append(listingEntryPath(path, 2 * listingPageSize) + u'/');
            QCOMPARE(responseDate, snapshotDate);
        }
        QCOMPARE(subfolders.constFirst().constFirst().toStringList(), expectedSubfolders);
        for (auto index = 0; index < total; ++index) {
            QCOMPARE(entries.at(index).constFirst().toString(), listingEntryPath(path, index));
        }
    }

private:
    enum class PageResult {
        Cached,
        ReplacementToken,
        MissingMarker,
        PaginatedFallback,
        ShortPage,
        DuplicateEntry,
        HttpError,
    };

    static constexpr auto listingPageSize = 500;

    static QString listingEntryPath(const QString &folder, int index)
    {
        return index == 0 ? folder : folder + u"/item-"_s + QString::number(index);
    }

    static FakePropfindReply *listingReply(QNetworkAccessManager::Operation operation, const QNetworkRequest &request, int begin, int end)
    {
        const auto folder = request.url().path();
        constexpr auto davNamespace = u"DAV:";
        constexpr auto owncloudNamespace = u"http://owncloud.org/ns";
        auto xml = QByteArray{};
        auto writer = QXmlStreamWriter(&xml);
        writer.writeStartDocument();
        writer.writeNamespace(davNamespace, u"d");
        writer.writeNamespace(owncloudNamespace, u"oc");
        writer.writeStartElement(davNamespace, u"multistatus");
        for (auto index = begin; index < end; ++index) {
            const auto isFolder = index % listingPageSize == 0;
            auto path = listingEntryPath(folder, index);
            if (isFolder) {
                path += u'/';
            }
            writer.writeStartElement(davNamespace, u"response");
            writer.writeTextElement(davNamespace, u"href", path);
            writer.writeStartElement(davNamespace, u"propstat");
            writer.writeStartElement(davNamespace, u"prop");
            writer.writeStartElement(davNamespace, u"resourcetype");
            if (isFolder) {
                writer.writeEmptyElement(davNamespace, u"collection");
            }
            writer.writeEndElement();
            writer.writeTextElement(owncloudNamespace, u"fileid", QString::number(index + 1));
            writer.writeEndElement();
            writer.writeTextElement(davNamespace, u"status", u"HTTP/1.1 200 OK");
            writer.writeEndElement();
            writer.writeEndElement();
        }
        writer.writeEndElement();
        writer.writeEndDocument();

        const auto reply = new FakePropfindReply(xml, operation, request, nullptr);
        reply->open(QIODevice::ReadOnly);
        return reply;
    }
};

QTEST_GUILESS_MAIN(TestRemoteDiscovery)
#include "testremotediscovery.moc"
