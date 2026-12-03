/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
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

namespace
{
QStringList qmlTypeErrors;
QtMessageHandler previousMessageHandler = nullptr;

const auto reportPath = u"Documents/report.pdf"_s;

/** @brief Records QML TypeErrors and forwards every message to the previously installed handler. */
void recordQmlTypeErrors(const QtMsgType type, const QMessageLogContext &context, const QString &message)
{
    if (message.contains("TypeError"_L1)) {
        qmlTypeErrors.append(message);
    }
    if (previousMessageHandler) {
        previousMessageHandler(type, context, message);
    }
}

/** @brief Creates the local report file, answers every server request with an error and returns a guard that closes all windows and folders. */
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
        qmlTypeErrors.clear();
        previousMessageHandler = qInstallMessageHandler(recordQmlTypeErrors);
        const auto restoreMessageHandler = qScopeGuard([] {
            qInstallMessageHandler(previousMessageHandler);
        });
        Systray::instance()->createFileActivityDialog(localPath);

        const auto fileDetailsWindow = visibleFileDetailsWindow(localPath);
        QVERIFY(fileDetailsWindow);
        QVERIFY2(qmlTypeErrors.isEmpty(), qPrintable(qmlTypeErrors.join(u'\n')));
        QCOMPARE(fileDetailsWindow->title(), u"File details of report.pdf · %1"_s.arg(Theme::instance()->appNameGUI()));
    }

    void thumbnailUrlRequestsServerPreview()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanup = setUpReportFolder(fakeFolder);
        QVERIFY(addPausedFolderWithRecord(fakeFolder, reportPath, ItemTypeFile));

        FileDetails fileDetails;
        fileDetails.setLocalPath(fakeFolder.localPath() + reportPath);

        const auto providerPrefix = u"image://tray-image-provider/"_s;
        const auto thumbnailUrl = fileDetails.thumbnailUrl();
        QVERIFY(thumbnailUrl.startsWith(providerPrefix));

        const auto previewUrl = QUrl(thumbnailUrl.mid(providerPrefix.size()));
        const auto accountUrl = fakeFolder.account()->url();
        QCOMPARE(previewUrl.host(), accountUrl.host());
        QCOMPARE(previewUrl.path(), accountUrl.path() + u"/index.php/core/preview"_s);
        const auto query = QUrlQuery(previewUrl);
        QCOMPARE(query.queryItemValue(u"fileId"_s), u"42"_s);
        QCOMPARE(query.queryItemValue(u"x"_s), u"256"_s);
        QCOMPARE(query.queryItemValue(u"y"_s), u"256"_s);
        QCOMPARE(query.queryItemValue(u"a"_s), u"true"_s);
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

private:
    QTemporaryDir _configDir;
};

QTEST_MAIN(TestFileDetailsWindow)
#include "testfiledetailswindow.moc"
