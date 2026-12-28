/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "config.h"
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
#include "gui/socketapi/socketapi.h"
#include "gui/systray.h"
#include "gui/tray/usermodel.h"
#include "syncengine.h"
#include "syncenginetestutils.h"
#include "syncfilestatustracker.h"
#include "testhelper.h"
#include "theme.h"

#include <QGuiApplication>
#include <QPointer>
#include <QQmlApplicationEngine>
#include <QQuickItem>
#include <QQuickWindow>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QUrlQuery>

using namespace OCC;
using namespace Qt::StringLiterals;

constexpr auto notFoundStatusCode = 404;

/** @brief Returns the visible windows for @p localPath that were created from the QML document @p qmlTypeName. */
static QList<QQuickWindow *> visibleWindowsForPath(const QString &localPath, const QString &qmlTypeName)
{
    auto matches = QList<QQuickWindow *>{};
    const auto windows = QGuiApplication::topLevelWindows();
    for (const auto window : windows) {
        const auto quickWindow = qobject_cast<QQuickWindow *>(window);
        if (quickWindow && quickWindow->isVisible() && quickWindow->property("localPath").toString() == localPath
            && QString::fromLatin1(quickWindow->metaObject()->className()).startsWith(qmlTypeName + "_QMLTYPE_"_L1)) {
            matches.append(quickWindow);
        }
    }
    return matches;
}

class TestSystrayFileDetails : public QObject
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

    void cleanupTestCase()
    {
        const auto engine = QPointer<QQmlApplicationEngine>(Systray::instance()->trayEngine());
        Systray::instance()->deleteLater();
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        QVERIFY(engine.isNull());
    }

    void opensUnifiedSharingDialogOnlyForSharingPage_data()
    {
        QTest::addColumn<Systray::FileDetailsPage>("page");
        QTest::addColumn<bool>("unifiedSharingAvailable");
        QTest::addColumn<QString>("fileId");
        QTest::addColumn<bool>("expected");

        const auto fileId = u"42"_s;
        QTest::newRow("sharing with capability and file id") << Systray::FileDetailsPage::Sharing << true << fileId << true;
        QTest::newRow("sharing without capability") << Systray::FileDetailsPage::Sharing << false << fileId << false;
        QTest::newRow("sharing without file id") << Systray::FileDetailsPage::Sharing << true << QString() << false;
        QTest::newRow("activity with capability and file id") << Systray::FileDetailsPage::Activity << true << fileId << false;
        QTest::newRow("activity without capability") << Systray::FileDetailsPage::Activity << false << fileId << false;
    }

    void opensUnifiedSharingDialogOnlyForSharingPage()
    {
        QFETCH(Systray::FileDetailsPage, page);
        QFETCH(bool, unifiedSharingAvailable);
        QFETCH(QString, fileId);
        QFETCH(bool, expected);

        QCOMPARE(Systray::opensUnifiedSharingDialog(page, unifiedSharingAvailable, fileId), expected);
    }

    void activityRequestOpensFileDetailsWithUnifiedSharing()
    {
        const auto folderMan = FolderMan::instance();
        auto requestedFileIds = QStringList{};
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        const auto cleanup = qScopeGuard([folderMan] {
            const auto windows = QGuiApplication::topLevelWindows();
            for (const auto window : windows) {
                window->close();
            }
            folderMan->unloadAndDeleteAllFolders();
        });

        fakeFolder.setServerOverride([this, &requestedFileIds](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            if (request.url().path().endsWith(u"/sharing/api/v1/shares"_s)) {
                requestedFileIds.append(QUrlQuery(request.url()).queryItemValue(u"filterSourceTypeValue"_s));
            }
            return new FakeErrorReply(operation, request, this, notFoundStatusCode);
        });

        const auto account = fakeFolder.account();
        const auto legacySharing = QVariantMap{{u"api_enabled"_s, true}};
        account->setCapabilities({
            {u"files_sharing"_s, legacySharing},
            {u"sharing"_s, QVariantMap{}},
        });
        QVERIFY(account->capabilities().unifiedSharingAvailable());

        const auto folder = folderMan->addFolder(&fakeFolder.accountState(), folderDefinition(fakeFolder.localPath()));
        QVERIFY(folder);
        folder->setSyncPaused(true);

        auto record = SyncJournalFileRecord{};
        record._path = "A/a1"_ba;
        record._fileId = "42oc123xyz987e"_ba;
        record._inode = 1;
        record._modtime = QDateTime::currentSecsSinceEpoch();
        record._type = ItemTypeFile;
        record._etag = "etag"_ba;
        QVERIFY(folder->journalDb()->setFileRecord(record));

        const auto localPath = QString(fakeFolder.localPath() + u"A/a1"_s);
        const auto fileDetailsWindowType = u"FileDetailsWindow"_s;
        const auto shareDialogType = u"ShareDialog"_s;
        const auto tray = Systray::instance();

        tray->createShareDialog(localPath);
        const auto sharingWindows = visibleWindowsForPath(localPath, shareDialogType);
        QCOMPARE(sharingWindows.size(), 1);
#ifdef Q_OS_MACOS
        QVERIFY(!sharingWindows.constFirst()->flags().testFlag(Qt::ExpandedClientAreaHint));
        QVERIFY(!sharingWindows.constFirst()->flags().testFlag(Qt::NoTitleBarBackgroundHint));
#endif
        QVERIFY(visibleWindowsForPath(localPath, fileDetailsWindowType).isEmpty());

        // Mirrors the application wiring of the file manager "Activity" entry.
        const auto activityConnection = connect(folderMan->socketApi(), &SocketApi::fileActivityCommandReceived, tray, &Systray::createFileActivityDialog);
        const auto disconnectActivity = qScopeGuard([activityConnection] {
            disconnect(activityConnection);
        });
        auto listener = static_cast<SocketListener *>(nullptr);
        QVERIFY(QMetaObject::invokeMethod(folderMan->socketApi(),
                                          "command_ACTIVITY",
                                          Qt::DirectConnection,
                                          Q_ARG(QString, localPath),
                                          Q_ARG(OCC::SocketListener *, listener)));

        const auto fileDetailsWindows = visibleWindowsForPath(localPath, fileDetailsWindowType);
        QCOMPARE(fileDetailsWindows.size(), 1);
        const auto activityTab = fileDetailsWindows.constFirst()->findChild<QObject *>(u"fileDetailsActivityTab"_s);
        QVERIFY(activityTab);
        QVERIFY(activityTab->property("checked").toBool());
        const auto shareDialogs = visibleWindowsForPath(localPath, shareDialogType);
        QCOMPARE(shareDialogs.size(), 1);

        tray->createShareDialog(localPath);
        QCOMPARE(visibleWindowsForPath(localPath, shareDialogType), shareDialogs);
        QVERIFY(activityTab->property("checked").toBool());

        const auto secondPath = QString(fakeFolder.localPath() + u"A/a2"_s);
        tray->createShareDialog(secondPath, u"99"_s);
        const auto otherDialogs = visibleWindowsForPath(secondPath, shareDialogType);
        QCOMPARE(otherDialogs.size(), 1);
        record._fileId = "43oc123xyz987e"_ba;
        QVERIFY(folder->journalDb()->setFileRecord(record));
        Q_EMIT folder->syncEngine().syncFileStatusTracker().fileStatusChanged(localPath, SyncFileStatus(SyncFileStatus::StatusUpToDate));
        const auto detailsThumbnail = fileDetailsWindows.constFirst()->findChild<QQuickItem *>(u"fileDetailsThumbnailImage"_s);
        QVERIFY(detailsThumbnail);
        QCOMPARE(detailsThumbnail->property("source").toUrl().toString(),
                 u"image://tray-image-provider/file-preview/%1/42"_s.arg(account->uuid().toString(QUuid::WithoutBraces)));

        tray->createShareDialog(localPath);
        const auto replacement = visibleWindowsForPath(localPath, shareDialogType);
        QCOMPARE(replacement.size(), 1);
        QVERIFY(replacement.constFirst() != shareDialogs.constFirst());
        QCOMPARE(replacement.constFirst()->property("fileId").toString(), u"43"_s);
        QCOMPARE(requestedFileIds, QStringList({u"42"_s, u"99"_s, u"43"_s}));
        QCOMPARE(visibleWindowsForPath(secondPath, shareDialogType), otherDialogs);
#ifdef BUILD_FILE_PROVIDER_MODULE
        FakeFolder providerFolder{FileInfo { }};
        const auto domain = u"replacement-domain"_s;
        providerFolder.account()->setFileProviderDomainIdentifier(domain);
        providerFolder.setServerOverride([this](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeErrorReply(operation, request, this, notFoundStatusCode);
        });
        const auto state = AccountManager::instance()->addAccount(providerFolder.account());
        const auto removeAccount = qScopeGuard([state] {
            AccountManager::instance()->removeAccountState(state);
        });
        tray->slotShowFileProviderUnifiedSharingDialog(u"43"_s, localPath, u"/A/a1"_s, domain);
        const auto finderDialogs = visibleWindowsForPath(localPath, shareDialogType);
        QCOMPARE(finderDialogs.size(), 1);
        QCOMPARE(finderDialogs.constFirst()->property("account").value<AccountPtr>(), providerFolder.account());
        QCOMPARE(visibleWindowsForPath(secondPath, shareDialogType), otherDialogs);
        finderDialogs.constFirst()->close();
#else
        replacement.constFirst()->close();
#endif
        otherDialogs.constFirst()->close();
        tray->createShareDialog(localPath);
        const auto reopenedShareDialogs = visibleWindowsForPath(localPath, shareDialogType);
        QCOMPARE(reopenedShareDialogs.size(), 1);
        QCOMPARE(visibleWindowsForPath(localPath, fileDetailsWindowType), fileDetailsWindows);
        QVERIFY(activityTab->property("checked").toBool());

        reopenedShareDialogs.constFirst()->close();
        fileDetailsWindows.constFirst()->close();
        account->setCapabilities({{u"files_sharing"_s, legacySharing}});
        tray->createShareDialog(localPath);
        QVERIFY(visibleWindowsForPath(localPath, shareDialogType).isEmpty());
        const auto legacyWindows = visibleWindowsForPath(localPath, fileDetailsWindowType);
        QCOMPARE(legacyWindows.size(), 1);
        const auto legacyActivityTab = legacyWindows.constFirst()->findChild<QObject *>(u"fileDetailsActivityTab"_s);
        QVERIFY(legacyActivityTab);
        QVERIFY(!legacyActivityTab->property("checked").toBool());

        tray->createFileActivityDialog(localPath);
        QCOMPARE(visibleWindowsForPath(localPath, fileDetailsWindowType), legacyWindows);
        QVERIFY(legacyActivityTab->property("checked").toBool());
    }

private:
    QTemporaryDir _configDir;
};

QTEST_MAIN(TestSystrayFileDetails)
#include "testsystrayfiledetails.moc"
