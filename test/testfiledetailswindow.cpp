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
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "theme.h"

#include <QGuiApplication>
#include <QQuickWindow>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

constexpr auto notFoundStatusCode = 404;

namespace
{
QStringList qmlTypeErrors;
QtMessageHandler previousMessageHandler = nullptr;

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
        const auto folderMan = FolderMan::instance();
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.localModifier().mkdir(u"Documents"_s);
        fakeFolder.localModifier().insert(u"Documents/report.pdf"_s);
        const auto cleanup = qScopeGuard([folderMan] {
            const auto windows = QGuiApplication::topLevelWindows();
            for (const auto window : windows) {
                window->close();
            }
            folderMan->unloadAndDeleteAllFolders();
        });

        // The window loads activities and shares in the background; no server responses are needed here.
        fakeFolder.setServerOverride([this](const QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeErrorReply(operation, request, this, notFoundStatusCode);
        });

        const auto folder = folderMan->addFolder(&fakeFolder.accountState(), folderDefinition(fakeFolder.localPath()));
        QVERIFY(folder);
        folder->setSyncPaused(true);

        auto record = SyncJournalFileRecord{};
        record._path = "Documents/report.pdf"_ba;
        record._fileId = "42oc123xyz987e"_ba;
        record._inode = 1;
        record._modtime = QDateTime::currentSecsSinceEpoch();
        record._type = ItemTypeFile;
        record._etag = "etag"_ba;
        QVERIFY(folder->journalDb()->setFileRecord(record));

        const auto localPath = fakeFolder.localPath() + u"Documents/report.pdf"_s;
        qmlTypeErrors.clear();
        previousMessageHandler = qInstallMessageHandler(recordQmlTypeErrors);
        const auto restoreMessageHandler = qScopeGuard([] {
            qInstallMessageHandler(previousMessageHandler);
        });
        Systray::instance()->createFileActivityDialog(localPath);

        auto fileDetailsWindow = static_cast<QQuickWindow *>(nullptr);
        const auto windows = QGuiApplication::topLevelWindows();
        for (const auto window : windows) {
            if (window->isVisible() && window->property("localPath").toString() == localPath) {
                fileDetailsWindow = qobject_cast<QQuickWindow *>(window);
            }
        }
        QVERIFY(fileDetailsWindow);
        QVERIFY2(qmlTypeErrors.isEmpty(), qPrintable(qmlTypeErrors.join(u'\n')));
        QCOMPARE(fileDetailsWindow->title(), u"File details of report.pdf · %1"_s.arg(Theme::instance()->appNameGUI()));
    }

private:
    QTemporaryDir _configDir;
};

QTEST_MAIN(TestFileDetailsWindow)
#include "testfiledetailswindow.moc"
