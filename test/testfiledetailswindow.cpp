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

using namespace OCC;
using namespace Qt::StringLiterals;

constexpr auto notFoundStatusCode = 404;
constexpr auto imageLoadingStatus = 2; // QQuickImageBase::Loading

namespace
{
const auto reportPath = u"Documents/report.pdf"_s;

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

/** @brief Creates the local report, rejects server requests and closes the fixture's windows on exit. */
auto setUpReportFolder(FakeFolder &fakeFolder)
{
    fakeFolder.localModifier().mkdir(u"Documents"_s);
    fakeFolder.localModifier().insert(reportPath);

    // The window loads activities, shares and previews in the background; no server responses are needed here.
    fakeFolder.setServerOverride([&fakeFolder](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
        return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
    });

    const auto state = AccountManager::instance()->addAccount(fakeFolder.account());
    return qScopeGuard([path = QString(fakeFolder.localPath() + reportPath), state] {
        const auto window = QPointer<QQuickWindow>(visibleFileDetailsWindow(path));
        for (const auto &name : {u"fileDetailsIconImage"_s, u"fileDetailsThumbnailImage"_s}) {
            if (!window) {
                break;
            }
            const auto image = QPointer<QQuickItem>(window->findChild<QQuickItem *>(name));
            if (!QTest::qWaitFor([image] {
                    return !image || image->property("status").toInt() != imageLoadingStatus;
                })) {
                QTest::qFail(qPrintable(name + u" did not finish loading"_s), __FILE__, __LINE__);
            }
        }
        if (window) {
            window->close();
        }
        FolderMan::instance()->unloadAndDeleteAllFolders();
        AccountManager::instance()->removeAccountState(state);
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

QQuickWindow *openReport(FakeFolder &fakeFolder)
{
    if (!addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile)) {
        return nullptr;
    }
    const auto path = QString(fakeFolder.localPath() + reportPath);
    Systray::instance()->createFileActivityDialog(path);
    return visibleFileDetailsWindow(path);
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
        const auto fileDetailsWindow = openReport(fakeFolder);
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
        const auto removeOtherAccount = qScopeGuard([&] {
            manager->removeAccountState(otherState);
        });
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto accountUrl = fakeFolder.account()->url();
        QCOMPARE(otherFolder.account()->url(), accountUrl);

        fakeFolder.setServerOverride([&](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.url().path().endsWith(u"/core/preview"_s)) {
                previewUrl = request.url();
                return new FakePayloadReply(operation, request, preview.data(), &fakeFolder.syncEngine());
            }
            return new FakeErrorReply(operation, request, &fakeFolder.syncEngine(), notFoundStatusCode);
        });
        const auto window = openReport(fakeFolder);
        QVERIFY(window);
        QTRY_VERIFY(!previewUrl.isEmpty());
        QCOMPARE(previewUrl.host(), accountUrl.host());
        QCOMPARE(previewUrl.path(), accountUrl.path() + u"/index.php/core/preview"_s);
        const auto query = QUrlQuery(previewUrl);
        QCOMPARE(query.queryItemValue(u"fileId"_s), u"42"_s);
        QCOMPARE(query.queryItemValue(u"x"_s), u"256"_s);
        QCOMPARE(query.queryItemValue(u"y"_s), u"256"_s);
        QCOMPARE(query.queryItemValue(u"a"_s), u"true"_s);
        const auto thumbnail = window->findChild<QQuickItem *>(u"fileDetailsThumbnailImage"_s);
        QVERIFY(thumbnail);
        QTRY_VERIFY(thumbnail->isVisible());
    }

    void removingAccountCancelsOutstandingImage_data()
    {
        QTest::addColumn<bool>("preview");
        QTest::newRow("file preview") << true;
        QTest::newRow("activity icon") << false;
    }

    void removingAccountCancelsOutstandingImage()
    {
        QFETCH(bool, preview);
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
            request.setTransferTimeout(0);
            pending = new FakeHangingReply(operation, request, &fakeFolder.syncEngine());
            return pending;
        });

        const auto account = fakeFolder.account();
        const auto path =
            preview ? u"file-preview/%1/42"_s.arg(account->uuid().toString(QUuid::WithoutBraces)) : account->url().toString() + u"/activity.svg"_s;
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
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto window = openReport(fakeFolder);
        QVERIFY(window);
        const auto localPath = QString(fakeFolder.localPath() + reportPath);
        const auto folder = FolderMan::instance()->folderForPath(localPath);
        QVERIFY(folder);
        const auto thumbnail = window->findChild<QQuickItem *>(u"fileDetailsThumbnailImage"_s);
        const auto status = window->findChild<QQuickItem *>(u"fileDetailsSyncStatus"_s);
        QVERIFY(thumbnail && status);
        const auto preview = thumbnail->property("source").toUrl();
        QVERIFY(preview.path().endsWith(u"/42"_s));

        auto &tracker = folder->syncEngine().syncFileStatusTracker();
        Q_EMIT tracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusSync));
        QCOMPARE(status->property("text").toString(), u"Syncing"_s);
        auto record = SyncJournalFileRecord{};
        QVERIFY(folder->journalDb()->getFileRecord(reportPath, &record));
        record._fileId = "43oc123xyz987e"_ba;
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
        QVERIFY(openReport(first));
        QVERIFY(openReport(second));
        const auto firstPath = QString(first.localPath() + reportPath);
        const auto secondPath = QString(second.localPath() + reportPath);
        const auto folder = FolderMan::instance()->folderForPath(firstPath);
        QVERIFY(folder);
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

        Q_EMIT fileStatusTracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusError));
        QCOMPARE(syncStatusChangedSpy.count(), 1);
        QCOMPARE(fileDetails.syncStatusString(), u"Sync error"_s);

        Q_EMIT fileStatusTracker.fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusNone));
        QCOMPARE(syncStatusChangedSpy.count(), 2);
        QVERIFY(fileDetails.syncStatusString().isEmpty());
    }

    void viewSwitchShowsActivityAndSharing()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto fileDetailsWindow = openReport(fakeFolder);
        QVERIFY(fileDetailsWindow);

        const auto swipeView = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsSwipeView"_s);
        const auto activityTab = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsActivityTab"_s);
        const auto sharingTab = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsSharingTab"_s);
        QVERIFY(swipeView);
        QVERIFY(activityTab);
        QVERIFY(sharingTab);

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
        const auto cleanup = setUpReportFolder(fakeFolder);
        const auto fileDetailsWindow = openReport(fakeFolder);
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

        const auto thumbnailImage = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsThumbnailImage"_s);
        const auto iconImage = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsIconImage"_s);
        QVERIFY(thumbnailImage);
        QVERIFY(iconImage);
        QVERIFY(!thumbnailImage->property("source").toUrl().isEmpty());
        QVERIFY(iconImage->property("source").toUrl().path().endsWith(reportPath));

        // The server returns 404 for the preview.
        QTRY_VERIFY(thumbnailImage->property("status").toInt() != imageLoadingStatus);
        QVERIFY(iconImage->property("visible").toBool());
        QVERIFY(!thumbnailImage->property("visible").toBool());

        const auto page = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsPage"_s);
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
        const auto status = fileDetailsWindow->findChild<QQuickItem *>(u"fileDetailsSyncStatus"_s);
        QVERIFY(status);
        const auto color = status->property("color").value<QColor>();
        QCOMPARE(color.rgb(), expectedTextColor.rgb());
        QVERIFY(color.alphaF() > 0.5);
        for (const auto &name : {u"fileDetailsActivityTab"_s, u"fileDetailsSharingTab"_s}) {
            const auto tab = fileDetailsWindow->findChild<QQuickItem *>(name);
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
