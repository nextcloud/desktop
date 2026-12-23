/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "gui/accountmanager.h"
#include "gui/activity/sortedactivitylistmodel.h"
#include "gui/activity/syncstatussummary.h"
#include "gui/fileactivitylistmodel.h"
#include "gui/filedetails/datefieldbackend.h"
#include "gui/filedetails/filedetails.h"
#include "gui/filedetails/shareemodel.h"
#include "gui/filedetails/sharemodel.h"
#include "gui/filedetails/sortedsharemodel.h"
#include "gui/folderman.h"
#include "gui/systray.h"
#include "gui/tray/asyncimageresponse.h"
#include "gui/tray/usermodel.h"
#include "syncengine.h"
#include "syncenginetestutils.h"
#include "syncfilestatustracker.h"
#include "testhelper.h"
#include "theme.h"

#include <QBuffer>
#include <QGuiApplication>
#include <QPointer>
#include <QQuickItem>
#include <QQuickWindow>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QUrlQuery>
#include <utility>

using namespace OCC;
using namespace Qt::StringLiterals;

constexpr auto notFoundStatusCode = 404;
constexpr auto imageLoadingStatus = 2; // QQuickImageBase::Loading

namespace
{
const auto reportPath = u"Documents/report.pdf"_s;

/** @brief Finds the item named @p objectName among the visual descendants of @p item. */
QQuickItem *findItem(QQuickItem *item, const QString &objectName)
{
    const auto childItems = item->childItems();
    for (const auto child : childItems) {
        if (child->objectName() == objectName) {
            return child;
        }
        if (const auto found = findItem(child, objectName)) {
            return found;
        }
    }
    return nullptr;
}

/** @brief Creates the local report, rejects server requests and closes the fixture's windows on exit. */
auto setUpReportFolder(FakeFolder &fakeFolder)
{
    fakeFolder.localModifier().mkdir(u"Documents"_s);
    fakeFolder.localModifier().insert(reportPath);

    // The window loads activities, shares and previews in the background; no server responses are needed here.
    fakeFolder.setServerOverride([&fakeFolder](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
        return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
    });

    return qScopeGuard([folderPath = fakeFolder.localPath()] {
        // Waiting for an image also processes deferred deletion of replaced windows.
        auto windows = QList<QPointer<QQuickWindow>>{};
        const auto topLevels = QGuiApplication::topLevelWindows();
        for (const auto window : topLevels) {
            if (window->property("localPath").toString().startsWith(folderPath)) {
                windows.append(qobject_cast<QQuickWindow *>(window));
            }
        }
        for (const auto &window : std::as_const(windows)) {
            for (const auto &name : {u"fileDetailsIconImage"_s, u"fileDetailsThumbnailImage"_s}) {
                if (!window) {
                    break;
                }
                const auto image = QPointer<QQuickItem>(findItem(window->contentItem(), name));
                if (!QTest::qWaitFor([image] {
                        return !image || image->property("status").toInt() != imageLoadingStatus;
                    })) {
                    QTest::qFail(qPrintable(name + u" did not finish loading"_s), __FILE__, __LINE__);
                }
            }
            if (window) {
                window->close();
            }
        }
        FolderMan::instance()->unloadAndDeleteAllFolders();
    });
}

/** @brief Adds a paused sync folder for @p fakeFolder whose journal knows @p relativePath with the numeric file ID 42. */
Folder *addPausedFolderWithRecord(FakeFolder &fakeFolder, const QString &relativePath, const ItemType type)
{
    const auto folder = FolderMan::instance()->addFolder(&fakeFolder.accountState(), folderDefinition(fakeFolder.localPath()));
    if (!folder) {
        return nullptr;
    }
    folder->setSyncPaused(true);

    auto record = SyncJournalFileRecord{};
    record._path = relativePath.toUtf8();
    record._fileId = "42oc123xyz987e"_ba;
    record._inode = 1;
    record._modtime = QDateTime::currentSecsSinceEpoch();
    record._type = type;
    record._etag = "etag"_ba;
    return folder->journalDb()->setFileRecord(record) ? folder : nullptr;
}

/** @brief Returns the visible file details window for @p localPath, or nullptr. */
QQuickWindow *visibleFileDetailsWindow(const QString &localPath)
{
    const auto windows = QGuiApplication::topLevelWindows();
    for (const auto window : windows) {
        if (window->isVisible() && window->property("localPath").toString() == localPath) {
            return qobject_cast<QQuickWindow *>(window);
        }
    }
    return nullptr;
}
}

class TestFileDetailsWindow : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());

        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        qmlRegisterType<FileActivityListModel>("com.nextcloud.desktopclient", 1, 0, "FileActivityListModel");
        qmlRegisterType<Quick::DateFieldBackend>("com.nextcloud.desktopclient", 1, 0, "DateFieldBackend");
        qmlRegisterType<FileDetails>("com.nextcloud.desktopclient", 1, 0, "FileDetails");
        qmlRegisterType<ShareModel>("com.nextcloud.desktopclient", 1, 0, "ShareModel");
        qmlRegisterType<ShareeModel>("com.nextcloud.desktopclient", 1, 0, "ShareeModel");
        qmlRegisterType<SortedShareModel>("com.nextcloud.desktopclient", 1, 0, "SortedShareModel");
        qmlRegisterType<SortedActivityListModel>("com.nextcloud.desktopclient", 1, 0, "SortedActivityListModel");
        qmlRegisterType<SyncStatusSummary>("com.nextcloud.desktopclient", 1, 0, "SyncStatusSummary");
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", UserModel::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", Theme::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Systray", Systray::instance());

        Systray::instance()->createTrayEngine();
        QVERIFY(Systray::instance()->trayEngine());
    }

    void providerMetadataWithoutLocalFile()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto manager = AccountManager::instance();
        const auto state = manager->addAccount(fakeFolder.account());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        FileDetails details;
        QSignalSpy changed(&details, &FileDetails::fileChanged);
        auto item = QVariantMap{
            {u"localPath"_s, QString(fakeFolder.localPath() + u"online-only.pdf"_s)},
            {u"remotePath"_s, u"/Team/online-only.pdf"_s},
            {u"fileId"_s, u"4294967297"_s},
            {u"directory"_s, u"false"_s},
            {u"size"_s, u"1234"_s},
            {u"modified"_s, QDateTime::currentSecsSinceEpoch()},
            {u"status"_s, u"synced"_s},
            {u"lockOwner"_s, u"Alice"_s},
            {u"lockExpiry"_s, QDateTime::currentSecsSinceEpoch() + 3600},
        };
        details.setProviderItem(nullptr, item);
        details.setProviderItem(state, {});
        QCOMPARE(changed.count(), 0);

        details.setProviderItem(state, item);
        QCOMPARE(changed.count(), 1);
        QCOMPARE(details.name(), u"online-only.pdf"_s);
        QCOMPARE(details.syncStatusString(), u"Synced"_s);
        QVERIFY(details.lockExpireString().contains(u"Alice"_s));
        QVERIFY(!details.isFolder());
        QCOMPARE(details.thumbnailUrl(),
                 u"image://tray-image-provider/file-preview/%1/4294967297"_s.arg(state->account()->uuid().toString(QUuid::WithoutBraces)));

        item.remove(u"lockExpiry"_s);
        item.insert(u"directory"_s, u"true"_s);
        item.insert(u"status"_s, u"syncing"_s);
        details.setProviderItem(state, item);
        QVERIFY(details.isFolder());
        QVERIFY(details.thumbnailUrl().isEmpty());
        QVERIFY(details.lockExpireString().isEmpty());
        QCOMPARE(details.syncStatusString(), u"Syncing"_s);

        item.remove(u"fileId"_s);
        item.insert(u"directory"_s, u"false"_s);
        item.insert(u"status"_s, u"error"_s);
        details.setProviderItem(state, item);
        QVERIFY(details.thumbnailUrl().isEmpty());
        QCOMPARE(details.syncStatusString(), u"Sync error"_s);

        item.remove(u"status"_s);
        details.setProviderItem(state, item);
        QVERIFY(details.syncStatusString().isEmpty());
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    void providerLookupRetries_data()
    {
        QTest::addColumn<bool>("allowed");
        QTest::newRow("shareable") << true;
        QTest::newRow("denied") << false;
    }

    void providerLookupRetries()
    {
        QFETCH(bool, allowed);
        auto requests = 0;
        FakeFolder fakeFolder{FileInfo { }};
        const auto manager = AccountManager::instance();
        const auto domain = u"retry-provider-domain"_s;
        fakeFolder.account()->setFileProviderDomainIdentifier(domain);
        fakeFolder.account()->setCapabilities({{ u"files_sharing"_s, QVariantMap { { u"api_enabled"_s, true } } }});
        const auto state = manager->addAccount(fakeFolder.account());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        const auto item = QVariantMap{
            {u"localPath"_s, localPath},
            {u"remotePath"_s, u"/Documents/report.pdf"_s},
            {u"fileId"_s, u"42"_s},
        };
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *body) -> QNetworkReply * {
            if (request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() != "PROPFIND"_ba || !request.url().path().endsWith(reportPath) || !body
                || !body->peek(body->bytesAvailable()).contains("share-permissions")) {
                return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
            }
            if (++requests <= 2) {
                return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), 503);
            }
            const auto permissions = allowed ? SharePermissionShare : SharePermissionRead;
            const auto xml =
                uR"(<d:multistatus xmlns:d='DAV:' xmlns:oc='http://owncloud.org/ns' xmlns:ocs='http://open-collaboration-services.org/ns'>
                <d:response><d:propstat><d:prop><oc:fileid>42</oc:fileid><ocs:share-permissions>%1</ocs:share-permissions></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>)"_s.arg(permissions);
            return new FakePropfindReply(xml.toUtf8(), operation, request, &fakeFolder.syncEngine());
        });

        const auto tray = Systray::instance();
        tray->slotShowFileProviderLegacySharingDialog(item, domain);
        const auto window = visibleFileDetailsWindow(localPath);
        QVERIFY(window);
        const auto model = window->findChild<ShareModel *>();
        const auto disabled = findItem(window->contentItem(), u"sharingNotPossibleView"_s);
        const auto errorBox = findItem(window->contentItem(), u"sharingErrorBox"_s);
        const auto retry = findItem(window->contentItem(), u"retryProviderLookupButton"_s);
        QVERIFY(model && disabled && errorBox && retry);
        QTRY_VERIFY(model->providerLookupFailed());
        QCOMPARE(requests, 1);
        QVERIFY(!model->canShare());
        QVERIFY(!disabled->property("active").toBool());
        QVERIFY(errorBox->isVisible());
        QVERIFY(!errorBox->property("showCloseButton").toBool());

        tray->slotShowFileProviderLegacySharingDialog(item, domain);
        QCOMPARE(visibleFileDetailsWindow(localPath), window);
        QTRY_VERIFY(model->providerLookupFailed());
        QCOMPARE(requests, 2);
        QVERIFY(errorBox->isVisible() && retry->isVisible());

        QVERIFY(QMetaObject::invokeMethod(retry, "click"));
        QTRY_VERIFY(!model->fetchOngoing());
        QCOMPARE(requests, 3);
        QVERIFY(!model->providerLookupFailed());
        QVERIFY(!retry->isVisible());
        QCOMPARE(model->canShare(), allowed);
        QCOMPARE(disabled->property("active").toBool(), !allowed);
        tray->slotShowFileProviderLegacySharingDialog(item, domain);
        QCOMPARE(requests, 3);
    }

    void providerSharingOpensCombinedWindowWithoutSyncFolder()
    {
        FakeFolder fakeFolder{FileInfo { }};
        const auto manager = AccountManager::instance();
        const auto domain = u"test-provider-domain"_s;
        fakeFolder.account()->setFileProviderDomainIdentifier(domain);
        fakeFolder.account()->setCapabilities({{ u"files_sharing"_s, QVariantMap { { u"api_enabled"_s, true } } }});
        const auto state = manager->addAccount(fakeFolder.account());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto localPath = QString(fakeFolder.localPath() + u"online-only.pdf"_s);
        const auto item = QVariantMap{
            {u"localPath"_s, localPath},
            {u"remotePath"_s, u"/Team/online-only.pdf"_s},
            {u"fileId"_s, u"4294967297"_s},
            {u"directory"_s, u"false"_s},
            {u"size"_s, u"1234"_s},
            {u"modified"_s, QDateTime::currentSecsSinceEpoch()},
            {u"status"_s, u"synced"_s},
        };
        const auto tray = Systray::instance();
        tray->slotShowFileProviderLegacySharingDialog(item, u"missing"_s);
        QVERIFY(!visibleFileDetailsWindow(localPath));
        tray->slotShowFileProviderLegacySharingDialog(item, domain);
        const auto window = QPointer<QQuickWindow>(visibleFileDetailsWindow(localPath));
        QVERIFY(window);
        QVERIFY(window->title().contains(u"online-only.pdf"_s));
        const auto content = window->contentItem();
        const auto sharing = findItem(content, u"fileDetailsSharingTab"_s);
        const auto activity = findItem(content, u"fileDetailsActivityTab"_s);
        QVERIFY(sharing && activity);
        QVERIFY(sharing->property("checked").toBool());
        const auto thumbnail = findItem(content, u"fileDetailsThumbnailImage"_s);
        QVERIFY(thumbnail);
        QVERIFY(thumbnail->property("source").toUrl().path().endsWith(u"/4294967297"_s));
        QVERIFY(QMetaObject::invokeMethod(activity, "clicked"));
        QVERIFY(activity->property("checked").toBool());
        tray->slotShowFileProviderLegacySharingDialog(item, domain);
        QCOMPARE(visibleFileDetailsWindow(localPath), window.data());
        QVERIFY(sharing->property("checked").toBool());

        auto replacement = item;
        replacement.insert(u"fileId"_s, u"43"_s);
        tray->slotShowFileProviderLegacySharingDialog(replacement, domain);
        const auto updated = visibleFileDetailsWindow(localPath);
        QVERIFY(updated && updated != window.data());
        const auto newThumbnail = findItem(updated->contentItem(), u"fileDetailsThumbnailImage"_s);
        QVERIFY(newThumbnail);
        QVERIFY(newThumbnail->property("source").toUrl().path().endsWith(u"/43"_s));
        QTRY_VERIFY(window.isNull());
    }
#endif

    void providerActivityUsesServerFileId()
    {
        QUrl activityRequest;
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.account()->setCapabilities({{u"activity"_s, QVariantMap{}}});
        fakeFolder.setServerOverride([&](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            if (request.url().path().endsWith(u"/activity/filter"_s)) {
                activityRequest = request.url();
            }
            return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
        });
        FileActivityListModel model;
        model.setAccountState(&fakeFolder.accountState());
        QVERIFY(model.setProperty("providerFileId", u"invalid"_s));
        QVERIFY(activityRequest.isEmpty());
        QVERIFY(model.setProperty("providerFileId", u"4294967297"_s));
        QTRY_VERIFY(!activityRequest.isEmpty());
        const auto query = QUrlQuery(activityRequest);
        QCOMPARE(query.queryItemValue(u"object_type"_s), u"files"_s);
        QCOMPARE(query.queryItemValue(u"object_id"_s), u"4294967297"_s);
    }

    void titleNamesTheFile()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));

        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        Systray::instance()->createFileActivityDialog(localPath);

        const auto fileDetailsWindow = visibleFileDetailsWindow(localPath);
        QVERIFY(fileDetailsWindow);
        QCOMPARE(fileDetailsWindow->title(), u"File details of report.pdf · %1"_s.arg(Theme::instance()->appNameGUI()));
    }

    void thumbnailUrlRequestsServerPreview()
    {
        QUrl previewUrl;
        auto image = QImage(8, 8, QImage::Format_RGB32);
        image.fill(Qt::blue);
        QBuffer preview;
        QVERIFY(preview.open(QIODevice::WriteOnly));
        QVERIFY(image.save(&preview, "PNG"));
        FakeFolder otherFolder{FileInfo{}};
        FakeFolder fakeFolder{FileInfo{}};
        const auto manager = AccountManager::instance();
        const auto otherState = manager->addAccount(otherFolder.account());
        const auto ownerState = manager->addAccount(fakeFolder.account());
        const auto removeAccounts = qScopeGuard([&] {
            manager->removeAccountState(ownerState);
            manager->removeAccountState(otherState);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));
        const auto accountUrl = fakeFolder.account()->url();
        QCOMPARE(otherFolder.account()->url(), accountUrl);

        fakeFolder.setServerOverride([&](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.url().path().endsWith(u"/core/preview"_s)) {
                previewUrl = request.url();
                return new FakePayloadReply(operation, request, preview.data(), &fakeFolder.syncEngine());
            }
            return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
        });
        Systray::instance()->createFileActivityDialog(fakeFolder.localPath() + reportPath);
        QTRY_VERIFY(!previewUrl.isEmpty());
        QCOMPARE(previewUrl.host(), accountUrl.host());
        QCOMPARE(previewUrl.path(), accountUrl.path() + u"/index.php/core/preview"_s);
        const auto query = QUrlQuery(previewUrl);
        QCOMPARE(query.queryItemValue(u"fileId"_s), u"42"_s);
        QCOMPARE(query.queryItemValue(u"x"_s), u"256"_s);
        QCOMPARE(query.queryItemValue(u"y"_s), u"256"_s);
        QCOMPARE(query.queryItemValue(u"a"_s), u"true"_s);
        const auto window = visibleFileDetailsWindow(fakeFolder.localPath() + reportPath);
        QVERIFY(window);
        const auto thumbnail = findItem(window->contentItem(), u"fileDetailsThumbnailImage"_s);
        QVERIFY(thumbnail);
        QTRY_VERIFY(thumbnail->isVisible());
    }

    void removingAccountCancelsOutstandingPreview()
    {
        auto pending = QPointer<FakeHangingReply>{};
        FakeFolder fakeFolder{FileInfo{}};
        const auto manager = AccountManager::instance();
        auto state = QPointer<AccountState>(manager->addAccount(fakeFolder.account()));
        const auto cleanup = qScopeGuard([&] {
            if (state) {
                manager->removeAccountState(state);
            }
        });
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation operation, QNetworkRequest request, QIODevice *) -> QNetworkReply * {
            if (request.url().path().endsWith(u"/core/preview"_s)) {
                // This fake otherwise simulates a timeout on the next event loop turn.
                request.setTransferTimeout(0);
                pending = new FakeHangingReply(operation, request, &fakeFolder.syncEngine());
                return pending;
            }
            return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
        });

        const auto path = u"file-preview/%1/42"_s.arg(fakeFolder.account()->uuid().toString(QUuid::WithoutBraces));
        AsyncImageResponse response(path, {});
        QSignalSpy finished(&response, &QQuickImageResponse::finished);
        QTRY_VERIFY(pending);
        QCOMPARE(pending->thread(), manager->thread());
        QCOMPARE(finished.count(), 0);
        manager->removeAccountState(state);
        QVERIFY(pending);
        QCOMPARE(pending->error(), QNetworkReply::OperationCanceledError);
        QTRY_COMPARE(finished.count(), 1);
    }

    void headerKeepsPreviewWhileSyncStatusChanges()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto manager = AccountManager::instance();
        const auto state = manager->addAccount(fakeFolder.account());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto folder = addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile);
        QVERIFY(folder);
        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        Systray::instance()->createFileActivityDialog(localPath);
        const auto window = visibleFileDetailsWindow(localPath);
        QVERIFY(window);
        const auto thumbnail = findItem(window->contentItem(), u"fileDetailsThumbnailImage"_s);
        const auto status = findItem(window->contentItem(), u"fileDetailsSyncStatus"_s);
        QVERIFY(thumbnail && status);
        const auto preview = thumbnail->property("source").toUrl();
        QVERIFY(preview.path().endsWith(u"/42"_s));

        auto &tracker = folder->syncEngine().syncFileStatusTracker();
        Q_EMIT tracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusSync));
        QCOMPARE(status->property("text").toString(), u"Syncing"_s);
        auto record = SyncJournalFileRecord{};
        QVERIFY(folder->journalDb()->getFileRecord(reportPath, &record));
        record._etag = "new-revision"_ba;
        QVERIFY(folder->journalDb()->setFileRecord(record));
        Q_EMIT tracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusUpToDate));
        QCOMPARE(status->property("text").toString(), u"Synced"_s);
        QCOMPARE(thumbnail->property("source").toUrl(), preview);

        FolderMan::instance()->unloadAndDeleteAllFolders();
        QVERIFY(thumbnail->property("source").toUrl().isEmpty());
        QVERIFY(status->property("text").toString().isEmpty());
        QVERIFY(!status->isVisible());
    }

    void removingSyncFolderClosesOnlyItsFileDetailsWindows()
    {
        FakeFolder first{FileInfo{}};
        FakeFolder second{FileInfo{}};
        const auto firstCleanup = setUpReportFolder(first);
        const auto secondCleanup = setUpReportFolder(second);
        const auto folder = addPausedFolderWithRecord(first, reportPath, ItemTypeFile);
        QVERIFY(folder);
        QVERIFY(addPausedFolderWithRecord(second, reportPath, ItemTypeFile));

        const auto firstPath = QString(first.localPath() + reportPath);
        const auto secondPath = QString(second.localPath() + reportPath);
        Systray::instance()->createFileActivityDialog(firstPath);
        Systray::instance()->createFileActivityDialog(secondPath);
        QVERIFY(visibleFileDetailsWindow(firstPath));
        QVERIFY(visibleFileDetailsWindow(secondPath));

        FolderMan::instance()->removeFolder(folder);
        QVERIFY(!visibleFileDetailsWindow(firstPath));
        QVERIFY(visibleFileDetailsWindow(secondPath));
    }

    void thumbnailUrlIsEmptyWithoutServerPreview()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, u"Documents"_s, ItemTypeDirectory));
        fakeFolder.localModifier().insert(u"Documents/unsynced.txt"_s);

        FileDetails folderDetails;
        folderDetails.setLocalPath(fakeFolder.localPath() + u"Documents"_s);
        QVERIFY(folderDetails.thumbnailUrl().isEmpty());
        QVERIFY(!folderDetails.iconUrl().isEmpty());

        FileDetails unsyncedFileDetails;
        unsyncedFileDetails.setLocalPath(fakeFolder.localPath() + u"Documents/unsynced.txt"_s);
        QVERIFY(unsyncedFileDetails.thumbnailUrl().isEmpty());
        QVERIFY(!unsyncedFileDetails.iconUrl().isEmpty());
    }

    void syncStatusFollowsTheFileStatusTracker()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto folder = addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile);
        QVERIFY(folder);

        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        FileDetails fileDetails;
        fileDetails.setLocalPath(localPath);
        QCOMPARE(fileDetails.syncStatusString(), u"Synced"_s);

        QSignalSpy syncStatusChangedSpy(&fileDetails, &FileDetails::syncStatusChanged);
        auto &fileStatusTracker = folder->syncEngine().syncFileStatusTracker();

        Q_EMIT fileStatusTracker.fileStatusChanged(fakeFolder.localPath() + u"Documents"_s, SyncFileStatus(SyncFileStatus::StatusSync));
        QCOMPARE(syncStatusChangedSpy.count(), 0);
        QCOMPARE(fileDetails.syncStatusString(), u"Synced"_s);

        Q_EMIT fileStatusTracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusSync));
        QCOMPARE(syncStatusChangedSpy.count(), 1);
        QCOMPARE(fileDetails.syncStatusString(), u"Syncing"_s);

        Q_EMIT fileStatusTracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusError));
        QCOMPARE(syncStatusChangedSpy.count(), 2);
        QCOMPARE(fileDetails.syncStatusString(), u"Sync error"_s);

        Q_EMIT fileStatusTracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusNone));
        QCOMPARE(syncStatusChangedSpy.count(), 3);
        QVERIFY(fileDetails.syncStatusString().isEmpty());
    }

    void viewSwitchShowsActivityAndSharing()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));

        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        Systray::instance()->createFileActivityDialog(localPath);
        const auto fileDetailsWindow = visibleFileDetailsWindow(localPath);
        QVERIFY(fileDetailsWindow);

        const auto contentItem = fileDetailsWindow->contentItem();
        const auto swipeView = findItem(contentItem, u"fileDetailsSwipeView"_s);
        const auto activityTab = findItem(contentItem, u"fileDetailsActivityTab"_s);
        const auto sharingTab = findItem(contentItem, u"fileDetailsSharingTab"_s);
        QVERIFY(swipeView);
        QVERIFY(activityTab);
        QVERIFY(sharingTab);

        QCOMPARE(activityTab->property("text").toString(), u"Activity"_s);
        QCOMPARE(sharingTab->property("text").toString(), u"Sharing"_s);
        QVERIFY(sharingTab->property("visible").toBool());

        QCOMPARE(swipeView->property("currentIndex").toInt(), 0);
        QVERIFY(activityTab->property("checked").toBool());

        QVERIFY(QMetaObject::invokeMethod(sharingTab, "clicked"));
        QCOMPARE(swipeView->property("currentIndex").toInt(), 1);
        QVERIFY(sharingTab->property("checked").toBool());
        QVERIFY(!activityTab->property("checked").toBool());

        QVERIFY(QMetaObject::invokeMethod(activityTab, "clicked"));
        QCOMPARE(swipeView->property("currentIndex").toInt(), 0);
        QVERIFY(activityTab->property("checked").toBool());
        QVERIFY(!sharingTab->property("checked").toBool());
    }

    void headerFallsBackToFileIconAndFollowsPalette()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto manager = AccountManager::instance();
        const auto state = manager->addAccount(fakeFolder.account());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));

        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        Systray::instance()->createFileActivityDialog(localPath);
        const auto fileDetailsWindow = visibleFileDetailsWindow(localPath);
        QVERIFY(fileDetailsWindow);

        const auto palette = fileDetailsWindow->property("palette").value<QObject *>();
        QVERIFY(palette);
        const auto baseColor = QColor(42, 42, 42);
        const auto windowColor = QColor(53, 53, 53);
        const auto textColor = QColor(Qt::white);
        const auto windowTextColor = QColor(235, 235, 235);
        QVERIFY(palette->setProperty("base", baseColor));
        QVERIFY(palette->setProperty("window", windowColor));
        QVERIFY(palette->setProperty("button", QColor(127, 127, 127)));
        QVERIFY(palette->setProperty("placeholderText", QColor(44, 44, 44)));
        QVERIFY(palette->setProperty("text", textColor));
        QVERIFY(palette->setProperty("windowText", windowTextColor));

        FileDetails fileDetails;
        fileDetails.setLocalPath(localPath);

        const auto contentItem = fileDetailsWindow->contentItem();
        const auto thumbnailImage = findItem(contentItem, u"fileDetailsThumbnailImage"_s);
        const auto iconImage = findItem(contentItem, u"fileDetailsIconImage"_s);
        QVERIFY(thumbnailImage);
        QVERIFY(iconImage);
        QCOMPARE(thumbnailImage->property("source").toUrl().toString(), fileDetails.thumbnailUrl());
        QCOMPARE(iconImage->property("source").toUrl().toString(), fileDetails.iconUrl());

        // The server returns 404 for the preview.
        QTRY_VERIFY(thumbnailImage->property("status").toInt() != imageLoadingStatus);
        QCOMPARE(thumbnailImage->property("implicitWidth").toReal(), 0.0);
        QVERIFY(iconImage->property("visible").toBool());
        QVERIFY(!thumbnailImage->property("visible").toBool());

        const auto page = findItem(contentItem, u"fileDetailsPage"_s);
        QVERIFY(page);
#ifdef Q_OS_MACOS
        QVERIFY(!fileDetailsWindow->flags().testFlag(Qt::ExpandedClientAreaHint));
        QVERIFY(!fileDetailsWindow->flags().testFlag(Qt::NoTitleBarBackgroundHint));
        const auto expectedBackgroundColor = windowColor;
        const auto expectedTextColor = windowTextColor;
#else
        const auto expectedBackgroundColor = baseColor;
        const auto expectedTextColor = textColor;
#endif
        QCOMPARE(page->property("backgroundColor").value<QColor>(), expectedBackgroundColor);
        const auto status = findItem(contentItem, u"fileDetailsSyncStatus"_s);
        QVERIFY(status);
        const auto color = status->property("color").value<QColor>();
        QCOMPARE(color.rgb(), expectedTextColor.rgb());
        QVERIFY(color.alphaF() > 0.5);
        for (const auto &name : {u"fileDetailsActivityTab"_s, u"fileDetailsSharingTab"_s}) {
            const auto tab = findItem(contentItem, name);
            QVERIFY(tab);
            const auto background = tab->property("background").value<QQuickItem *>();
            const auto label = tab->property("contentItem").value<QQuickItem *>();
            QVERIFY(background && label);
            const auto selected = tab->property("checked").toBool();
            QCOMPARE(label->property("color").value<QColor>(), selected ? textColor : windowTextColor);
            const auto fill = background->property("color").value<QColor>();
            QCOMPARE(fill, selected ? baseColor : QColor(Qt::transparent));
        }
    }

private:
    QTemporaryDir _configDir;
};

QTEST_MAIN(TestFileDetailsWindow)
#include "testfiledetailswindow.moc"
