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
#include "gui/tray/usermodel.h"
#include "syncengine.h"
#include "syncenginetestutils.h"
#include "syncfilestatustracker.h"
#include "testhelper.h"
#include "theme.h"

#include <QGuiApplication>
#include <QQuickItem>
#include <QQuickWindow>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QUrlQuery>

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

/** @brief Creates the local report file, answers every server request with an error and returns a guard that closes all windows and folders.
 *
 * The guard waits for the header images to finish loading first, so that no image provider thread outlives the test.
 */
auto setUpReportFolder(FakeFolder &fakeFolder)
{
    fakeFolder.localModifier().mkdir(u"Documents"_s);
    fakeFolder.localModifier().insert(reportPath);

    // The window loads activities, shares and previews in the background; no server responses are needed here.
    fakeFolder.setServerOverride([&fakeFolder](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
        return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
    });

    return qScopeGuard([] {
        const auto windows = QGuiApplication::topLevelWindows();
        for (const auto window : windows) {
            if (const auto quickWindow = qobject_cast<QQuickWindow *>(window)) {
                for (const auto &imageName : {u"fileDetailsIconImage"_s, u"fileDetailsThumbnailImage"_s}) {
                    if (const auto image = findItem(quickWindow->contentItem(), imageName)) {
                        const auto finishedLoading = QTest::qWaitFor([image] {
                            return image->property("status").toInt() != imageLoadingStatus;
                        });
                        if (!finishedLoading) {
                            qWarning() << imageName << "is still loading while its window closes";
                        }
                    }
                }
            }
            window->close();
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

    void titleNamesTheFile()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));

        const auto localPath = fakeFolder.localPath() + reportPath;
        Systray::instance()->createFileActivityDialog(localPath);

        const auto fileDetailsWindow = visibleFileDetailsWindow(localPath);
        QVERIFY(fileDetailsWindow);
        QCOMPARE(fileDetailsWindow->title(), u"File details of report.pdf · %1"_s.arg(Theme::instance()->appNameGUI()));
    }

    void thumbnailUrlRequestsServerPreview()
    {
        QUrl previewUrl;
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

        fakeFolder.setServerOverride([&](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            if (request.url().path().endsWith(u"/core/preview"_s)) {
                previewUrl = request.url();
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
    }

    void thumbnailUrlIsEmptyAfterTheFolderWasRemoved()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto manager = AccountManager::instance();
        const auto state = manager->addAccount(fakeFolder.account());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));

        FileDetails fileDetails;
        fileDetails.setLocalPath(fakeFolder.localPath() + reportPath);
        QVERIFY(!fileDetails.thumbnailUrl().isEmpty());

        FolderMan::instance()->unloadAndDeleteAllFolders();
        QVERIFY(fileDetails.thumbnailUrl().isEmpty());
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

        const auto localPath = fakeFolder.localPath() + reportPath;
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

        const auto localPath = fakeFolder.localPath() + reportPath;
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

#ifdef Q_OS_MACOS
        constexpr auto expectSegmentedControl = true;
#else
        constexpr auto expectSegmentedControl = false;
#endif
        QCOMPARE(activityTab->property("segmented").toBool(), expectSegmentedControl);
        QCOMPARE(sharingTab->property("segmented").toBool(), expectSegmentedControl);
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

        const auto localPath = fakeFolder.localPath() + reportPath;
        Systray::instance()->createFileActivityDialog(localPath);
        const auto fileDetailsWindow = visibleFileDetailsWindow(localPath);
        QVERIFY(fileDetailsWindow);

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
        constexpr auto expectedBackgroundRole = QPalette::Window;
#else
        constexpr auto expectedBackgroundRole = QPalette::Base;
#endif
        QCOMPARE(page->property("backgroundColor").value<QColor>(), fileDetailsWindow->property("palette").value<QPalette>().color(expectedBackgroundRole));
    }

private:
    QTemporaryDir _configDir;
};

QTEST_MAIN(TestFileDetailsWindow)
#include "testfiledetailswindow.moc"
