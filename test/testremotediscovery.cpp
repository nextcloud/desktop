/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud, Inc.
 * SPDX-License-Identifier: CC0-1.0
 * 
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "networkjobs.h"
#include "syncenginetestutils.h"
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

// Entries of "big" without the directory itself: the listing spans three pages
constexpr auto bigFolderChildCount = 2 * LsColJob::paginationPageSize + LsColJob::paginationPageSize / 2;
constexpr auto paginatingServerVersion = "33.0.0";
constexpr auto listingTimeout = std::chrono::seconds{30};

QString bigFolderFile(qint64 index)
{
    return u"big/file%1"_s.arg(index, 4, 10, u'0');
}

// "big" holds a directory, files and another directory, in listing order
FileInfo remoteStateWithBigFolder(qint64 childCount = bigFolderChildCount)
{
    auto remoteState = FileInfo::A12_B12_C12_S12();
    remoteState.mkdir(u"big"_s);
    remoteState.mkdir(u"big/aaa-dir"_s);
    remoteState.insert(u"big/aaa-dir/inside"_s);
    for (auto index = qint64{0}; index < childCount - 2; ++index) {
        remoteState.insert(bigFolderFile(index));
    }
    remoteState.mkdir(u"big/zzz-dir"_s);
    remoteState.insert(u"big/zzz-dir/inside"_s);
    return remoteState;
}

bool isBigFolderPropfind(const QNetworkRequest &request)
{
    return request.attribute(QNetworkRequest::CustomVerbAttribute).toString() == u"PROPFIND"_s && request.url().path().endsWith(u"/big"_s);
}

struct DirectoryListing {
    QList<std::pair<QString, QMap<QString, QString>>> entries;
    QList<QStringList> subfolderSignals;
    int restarts = 0;
    int errors = 0;
    int successes = 0;
};

DirectoryListing listDirectory(FakeFolder &fakeFolder, const QString &path, bool paginationEnabled)
{
    DirectoryListing listing;
    QObject owner;
    auto job = new LsColJob(fakeFolder.account(), path);
    job->setParent(&owner);
    job->setProperties(LsColJob::defaultProperties(LsColJob::FolderType::ChildFolder, fakeFolder.account()));
    job->setPaginationEnabled(paginationEnabled);
    QObject::connect(job, &LsColJob::directoryListingIterated, job, [&listing](const QString &name, const QMap<QString, QString> &properties) {
        listing.entries.append({name, properties});
    });
    QObject::connect(job, &LsColJob::directoryListingSubfolders, job, [&listing](const QStringList &subfolders) {
        listing.subfolderSignals.append(subfolders);
    });
    QObject::connect(job, &LsColJob::listingRestarted, job, [&listing] {
        listing.entries.clear();
        ++listing.restarts;
    });
    QObject::connect(job, &LsColJob::finishedWithError, job, [&listing] {
        ++listing.errors;
    });
    QObject::connect(job, &LsColJob::finishedWithoutError, job, [&listing] {
        ++listing.successes;
    });
    QSignalSpy destroyedSpy(job, &QObject::destroyed);
    job->start();
    if (destroyedSpy.isEmpty() && !destroyedSpy.wait(listingTimeout)) {
        QTest::qFail("Directory listing timed out", __FILE__, __LINE__);
    }
    return listing;
}

enum class BrokenPage {
    ServerError,
    Incomplete,
    MissingHeader,
    RepeatedFirstPage,
    Overlap,
    OtherListing,
};

enum ErrorKind : int {
    // Lower code are corresponding to HTML error code
    InvalidXML = 1000,
    Timeout,
};

Q_DECLARE_METATYPE(ErrorCategory)
Q_DECLARE_METATYPE(BrokenPage)

class TestRemoteDiscovery : public QObject
{
    Q_OBJECT

    static constexpr auto listingFileCount = 1000;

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

    void testPreferMinimalOnlyForListings()
    {
        FakeFolder folder{{}, {}, {}, false};
        const auto listing = new LsColJob(folder.account(), u"/"_s);
        listing->setProperties({"resourcetype"});
        QSignalSpy listed(listing, &LsColJob::finishedWithoutError);
        listing->start();
        const auto request = listing->reply()->request();
        QCOMPARE(request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray(), "PROPFIND"_ba);
        QCOMPARE(request.rawHeader("Depth"), "1"_ba);
        QCOMPARE(request.rawHeader("Prefer"), "return=minimal"_ba);
        QVERIFY(listed.wait());

        const auto single = new PropfindJob(folder.account(), u"/"_s);
        single->setProperties({"resourcetype"});
        QSignalSpy fetched(single, &PropfindJob::result);
        single->start();
        QCOMPARE(single->reply()->request().rawHeader("Depth"), "0"_ba);
        QVERIFY(!single->reply()->request().hasRawHeader("Prefer"));
        QVERIFY(fetched.wait());
    }

    void benchmarkListingParser_data()
    {
        auto root = FileInfo{};
        for (auto i = 0; i < listingFileCount; ++i) {
            root.insert(u"file%1.txt"_s.arg(i));
        }
        const auto minimal = FakePropfindReply(root, QNetworkAccessManager::CustomOperation, QNetworkRequest(sRootUrl2), nullptr).payload;
        auto full = minimal;
        full.replace("</d:response>",
                     "<d:propstat><d:prop><oc:downloadURL/><oc:dDC/></d:prop>"
                     "<d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>");
        QCOMPARE(full.count("404 Not Found"), listingFileCount + 1);
        QTest::addColumn<QByteArray>("xml");
        QTest::newRow("full") << full;
        QTest::newRow("minimal") << minimal;
    }

    void benchmarkListingParser()
    {
        QFETCH(QByteArray, xml);
        const auto path = sRootUrl2.path();
        QBENCHMARK {
            auto parser = LsColXMLParser{};
            auto info = QHash<QString, ExtraFolderInfo>{};
            QVERIFY(parser.parse(xml, &info, path));
            QCOMPARE(info.size(), listingFileCount + 1);
        }
    }

    void testPaginatedListingMatchesListingWithoutPages_data()
    {
        QTest::addColumn<qint64>("entryCount");
        QTest::addColumn<int>("pageCount");

        QTest::newRow("partial final page") << bigFolderChildCount + 1 << 3;
        QTest::newRow("two full pages") << 2 * LsColJob::paginationPageSize << 2;
    }

    void testPaginatedListingMatchesListingWithoutPages()
    {
        QFETCH(const qint64, entryCount);
        QFETCH(const int, pageCount);

        FakeFolder fakeFolder{remoteStateWithBigFolder(entryCount - 1), {}, {}, false};
        fakeFolder.setServerVersion(QString::fromLatin1(paginatingServerVersion));
        fakeFolder.networkAccessManager()->setPropfindPaginationEnabled(true);

        QList<QNetworkRequest> requests;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (isBigFolderPropfind(request)) {
                requests.append(request);
            }
            return nullptr;
        });

        const auto unpaginated = listDirectory(fakeFolder, u"big"_s, false);
        QCOMPARE(requests.size(), 1);
        QVERIFY(!requests.first().hasRawHeader("X-NC-Paginate"));
        QCOMPARE(unpaginated.successes, 1);
        QCOMPARE(unpaginated.entries.size(), entryCount);

        requests.clear();
        const auto paginated = listDirectory(fakeFolder, u"big"_s, true);
        QCOMPARE(requests.size(), pageCount);
        QCOMPARE(requests.at(0).rawHeader("X-NC-Paginate"), "true"_ba);
        QCOMPARE(requests.at(0).rawHeader("X-NC-Paginate-Count"), QByteArray::number(LsColJob::paginationPageSize));
        QVERIFY(!requests.at(0).hasRawHeader("X-NC-Paginate-Token"));
        for (auto page = 1; page < requests.size(); ++page) {
            QVERIFY(!requests.at(page).hasRawHeader("X-NC-Paginate"));
            QVERIFY(!requests.at(page).rawHeader("X-NC-Paginate-Token").isEmpty());
            QCOMPARE(requests.at(page).rawHeader("X-NC-Paginate-Offset"), QByteArray::number(page * LsColJob::paginationPageSize));
            QCOMPARE(requests.at(page).rawHeader("X-NC-Paginate-Count"), QByteArray::number(LsColJob::paginationPageSize));
        }

        QCOMPARE(paginated.successes, 1);
        QCOMPARE(paginated.errors, 0);
        QCOMPARE(paginated.restarts, 0);
        QCOMPARE(paginated.entries, unpaginated.entries);
        QCOMPARE(paginated.subfolderSignals, unpaginated.subfolderSignals);
        QCOMPARE(paginated.subfolderSignals.size(), 1);
        QVERIFY(paginated.subfolderSignals.first().last().endsWith(u"/big/zzz-dir/"_s));
    }

    void testInvalidPaginationHeaders_data()
    {
        QTest::addColumn<QByteArray>("token");
        QTest::addColumn<QByteArray>("total");

        QTest::newRow("missing token") << QByteArray{} << QByteArray::number(LsColJob::paginationPageSize + 1);
        QTest::newRow("missing total") << "token"_ba << QByteArray{};
        QTest::newRow("invalid total") << "token"_ba << "invalid"_ba;
        QTest::newRow("negative total") << "token"_ba << "-1"_ba;
    }

    void testInvalidPaginationHeaders()
    {
        QFETCH(QByteArray, token);
        QFETCH(QByteArray, total);

        FakeFolder folder{FileInfo::A12_B12_C12_S12(), {}, {}, false};
        folder.setServerVersion(QString::fromLatin1(paginatingServerVersion));
        folder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (!request.hasRawHeader("X-NC-Paginate")) {
                return nullptr;
            }
            auto reply = new FakePropfindReply(folder.remoteModifier(), op, request, this);
            reply->setRawHeader("X-NC-Paginate", "true");
            reply->setRawHeader("X-NC-Paginate-Token", token);
            reply->setRawHeader("X-NC-Paginate-Total", total);
            return reply;
        });

        const auto listing = listDirectory(folder, u"A"_s, true);
        QCOMPARE(listing.errors, 1);
        QCOMPARE(listing.successes, 0);
        QVERIFY(listing.entries.isEmpty());
    }

    void testTruncatedFinalPage()
    {
        FakeFolder folder{remoteStateWithBigFolder(), {}, {}, false};
        folder.setServerVersion(QString::fromLatin1(paginatingServerVersion));
        folder.networkAccessManager()->setPropfindPaginationEnabled(true);

        constexpr auto finalOffset = 2 * LsColJob::paginationPageSize;
        folder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.rawHeader("X-NC-Paginate-Offset") != QByteArray::number(finalOffset)) {
                return nullptr;
            }
            auto reply = new FakePropfindReply(folder.remoteModifier(), op, request, this);
            auto entries = reply->responses.mid(finalOffset);
            entries.removeLast();
            reply->payload = FakePropfindReply::multistatusPayload(entries);
            reply->setRawHeader("X-NC-Paginate", "true");
            return reply;
        });

        const auto listing = listDirectory(folder, u"big"_s, true);
        QCOMPARE(listing.errors, 1);
        QCOMPARE(listing.successes, 0);
    }

    void testPaginatedListingRestartsWhenServerForgetsToken()
    {
        FakeFolder fakeFolder{remoteStateWithBigFolder(), {}, {}, false};
        fakeFolder.setServerVersion(QString::fromLatin1(paginatingServerVersion));
        fakeFolder.networkAccessManager()->setPropfindPaginationEnabled(true);
        fakeFolder.networkAccessManager()->setPropfindPaginationCacheAvailable(false);

        auto requestCount = 0;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            requestCount += isBigFolderPropfind(request) ? 1 : 0;
            return nullptr;
        });

        const auto unpaginated = listDirectory(fakeFolder, u"big"_s, false);
        requestCount = 0;
        const auto restarted = listDirectory(fakeFolder, u"big"_s, true);

        QCOMPARE(requestCount, 2);
        QCOMPARE(restarted.restarts, 1);
        QCOMPARE(restarted.successes, 1);
        QCOMPARE(restarted.errors, 0);
        QCOMPARE(restarted.entries, unpaginated.entries);
        QCOMPARE(restarted.subfolderSignals, unpaginated.subfolderSignals);
    }

    void testFullFirstPageWithoutPaginationHeadersIsListedAgain_data()
    {
        QTest::addColumn<bool>("headersLost");

        QTest::newRow("listing of exactly one page") << false;
        QTest::newRow("pagination headers lost") << true;
    }

    void testFullFirstPageWithoutPaginationHeadersIsListedAgain()
    {
        QFETCH(bool, headersLost);

        const auto childCount = headersLost ? bigFolderChildCount : LsColJob::paginationPageSize - 1;
        FakeFolder fakeFolder{remoteStateWithBigFolder(childCount), {}, {}, false};
        fakeFolder.setServerVersion(QString::fromLatin1(paginatingServerVersion));
        fakeFolder.networkAccessManager()->setPropfindPaginationEnabled(true);

        QList<QNetworkRequest> requests;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (!isBigFolderPropfind(request)) {
                return nullptr;
            }
            requests.append(request);
            if (!headersLost || !request.hasRawHeader("X-NC-Paginate")) {
                return nullptr;
            }
            const auto reply = new FakePropfindReply(fakeFolder.remoteModifier(), op, request, this);
            reply->payload = FakePropfindReply::multistatusPayload(reply->responses.first(LsColJob::paginationPageSize));
            return reply;
        });

        const auto unpaginated = listDirectory(fakeFolder, u"big"_s, false);
        requests.clear();
        const auto paginated = listDirectory(fakeFolder, u"big"_s, true);

        QCOMPARE(requests.size(), 2);
        QVERIFY(requests.at(0).hasRawHeader("X-NC-Paginate"));
        QVERIFY(!requests.at(1).hasRawHeader("X-NC-Paginate"));
        QVERIFY(!requests.at(1).hasRawHeader("X-NC-Paginate-Token"));
        QCOMPARE(paginated.restarts, 1);
        QCOMPARE(paginated.successes, 1);
        QCOMPARE(paginated.errors, 0);
        QCOMPARE(paginated.entries, unpaginated.entries);
        QCOMPARE(paginated.subfolderSignals, unpaginated.subfolderSignals);
    }

    void testPaginatedDiscovery_data()
    {
        QTest::addColumn<QString>("serverVersion");
        QTest::addColumn<bool>("serverPaginates");
        QTest::addColumn<bool>("serverCacheAvailable");
        QTest::addColumn<bool>("paginationRequested");
        QTest::addColumn<int>("expectedRequestCount");

        QTest::newRow("paginated") << QString::fromLatin1(paginatingServerVersion) << true << true << true << 3;
        QTest::newRow("server ignores pagination") << QString::fromLatin1(paginatingServerVersion) << false << true << true << 1;
        QTest::newRow("server forgets pagination token") << QString::fromLatin1(paginatingServerVersion) << true << false << true << 2;
        QTest::newRow("server with incomplete pages") << u"31.0.10"_s << true << true << false << 1;
    }

    void testPaginatedDiscovery()
    {
        QFETCH(QString, serverVersion);
        QFETCH(bool, serverPaginates);
        QFETCH(bool, serverCacheAvailable);
        QFETCH(bool, paginationRequested);
        QFETCH(int, expectedRequestCount);

        FakeFolder fakeFolder{remoteStateWithBigFolder(), {}, {}, false};
        fakeFolder.setServerVersion(serverVersion);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        fakeFolder.networkAccessManager()->setPropfindPaginationEnabled(serverPaginates);
        fakeFolder.networkAccessManager()->setPropfindPaginationCacheAvailable(serverCacheAvailable);
        QList<QNetworkRequest> requests;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (isBigFolderPropfind(request)) {
                requests.append(request);
                if (!serverCacheAvailable && request.hasRawHeader("X-NC-Paginate-Token")) {
                    fakeFolder.remoteModifier().remove(bigFolderFile(0));
                    fakeFolder.remoteModifier().insert(u"big/replacement"_s);
                }
            }
            return nullptr;
        });

        // one change on every page of the listing of "big"
        fakeFolder.remoteModifier().appendByte(bigFolderFile(10));
        fakeFolder.remoteModifier().insert(u"big/file1200-new"_s);
        fakeFolder.remoteModifier().appendByte(bigFolderFile(1500));
        fakeFolder.remoteModifier().remove(bigFolderFile(2400));
        fakeFolder.remoteModifier().insert(u"big/zzz-dir/new"_s);
        fakeFolder.localModifier().appendByte(u"A/a1"_s);

        ItemCompletedSpy completeSpy(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        QCOMPARE(requests.size(), expectedRequestCount);
        QCOMPARE(requests.first().hasRawHeader("X-NC-Paginate"), paginationRequested);
        if (!serverCacheAvailable) {
            QVERIFY(!fakeFolder.currentLocalState().find(bigFolderFile(0)));
            QVERIFY(fakeFolder.currentLocalState().find(u"big/replacement"_s));
        }
        QCOMPARE(completeSpy.findItem(bigFolderFile(10))->_instruction, CSYNC_INSTRUCTION_SYNC);
        QCOMPARE(completeSpy.findItem(u"big/file1200-new"_s)->_instruction, CSYNC_INSTRUCTION_NEW);
        QCOMPARE(completeSpy.findItem(bigFolderFile(1500))->_instruction, CSYNC_INSTRUCTION_SYNC);
        QCOMPARE(completeSpy.findItem(bigFolderFile(2400))->_instruction, CSYNC_INSTRUCTION_REMOVE);
        QCOMPARE(completeSpy.findItem(u"big/zzz-dir/new"_s)->_instruction, CSYNC_INSTRUCTION_NEW);
        QCOMPARE(completeSpy.findItem(u"A/a1"_s)->_instruction, CSYNC_INSTRUCTION_SYNC);

        QSet<QString> completedPaths;
        for (const auto &arguments : std::as_const(completeSpy)) {
            const auto path = arguments.first().value<SyncFileItemPtr>()->destination();
            QVERIFY2(!completedPaths.contains(path), qPrintable(path));
            completedPaths.insert(path);
        }
    }

    void testPaginatedDiscoveryFailsOnBrokenLaterPage_data()
    {
        QTest::addColumn<BrokenPage>("brokenPage");
        QTest::addColumn<bool>("syncSucceeds");

        // as for other errors on a subfolder, the folder is skipped
        QTest::newRow("server error") << BrokenPage::ServerError << true;
        // as for a listing that cannot be parsed, the sync stops
        QTest::newRow("incomplete page") << BrokenPage::Incomplete << false;
        QTest::newRow("missing pagination header") << BrokenPage::MissingHeader << false;
        QTest::newRow("repeated first page") << BrokenPage::RepeatedFirstPage << false;
        QTest::newRow("overlapping pages") << BrokenPage::Overlap << false;
        QTest::newRow("page of another listing") << BrokenPage::OtherListing << false;
    }

    void testPaginatedDiscoveryFailsOnBrokenLaterPage()
    {
        QFETCH(BrokenPage, brokenPage);
        QFETCH(bool, syncSucceeds);

        FakeFolder fakeFolder{remoteStateWithBigFolder(), {}, {}, false};
        fakeFolder.setServerVersion(QString::fromLatin1(paginatingServerVersion));
        QVERIFY(fakeFolder.syncOnce());
        fakeFolder.networkAccessManager()->setPropfindPaginationEnabled(true);

        auto brokenPageRequests = 0;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (!isBigFolderPropfind(request) || request.rawHeader("X-NC-Paginate-Offset") != QByteArray::number(LsColJob::paginationPageSize)) {
                return nullptr;
            }
            ++brokenPageRequests;
            if (brokenPage == BrokenPage::ServerError) {
                return new FakeErrorReply(op, request, this, 500);
            }
            const auto entryCount = brokenPage == BrokenPage::Incomplete ? LsColJob::paginationPageSize - 1 : LsColJob::paginationPageSize;
            const auto reply = new FakePropfindReply(fakeFolder.remoteModifier(), op, request, this);
            auto offset = brokenPage == BrokenPage::RepeatedFirstPage ? 0 : LsColJob::paginationPageSize;
            if (brokenPage == BrokenPage::Overlap) {
                --offset;
            }
            reply->payload = FakePropfindReply::multistatusPayload(reply->responses.mid(offset, entryCount));
            if (brokenPage != BrokenPage::MissingHeader) {
                reply->setRawHeader("X-NC-Paginate", "true");
            }
            if (brokenPage == BrokenPage::OtherListing) {
                reply->setRawHeader("X-NC-Paginate-Token", "another-listing");
                reply->setRawHeader("X-NC-Paginate-Total", QByteArray::number(bigFolderChildCount + 1));
            }
            return reply;
        });

        const auto bigFolderBefore = fakeFolder.currentLocalState().children[u"big"_s];
        fakeFolder.remoteModifier().appendByte(bigFolderFile(10));
        fakeFolder.remoteModifier().remove(bigFolderFile(2400));
        fakeFolder.remoteModifier().insert(u"A/new"_s);

        ItemCompletedSpy completeSpy(fakeFolder);
        QCOMPARE(fakeFolder.syncOnce(), syncSucceeds);

        QCOMPARE(brokenPageRequests, 1);
        QCOMPARE(fakeFolder.currentLocalState().children[u"big"_s], bigFolderBefore);
        if (syncSucceeds) {
            QCOMPARE(completeSpy.findItem(u"big"_s)->_instruction, CSYNC_INSTRUCTION_IGNORE);
            QCOMPARE(completeSpy.findItem(u"A/new"_s)->_instruction, CSYNC_INSTRUCTION_NEW);
        }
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
};

QTEST_GUILESS_MAIN(TestRemoteDiscovery)
#include "testremotediscovery.moc"
