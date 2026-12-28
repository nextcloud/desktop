/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "accountmanager.h"
#include "application.h"
#include "configfile.h"
#include "folderman.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

#include <QDialog>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTimer>
#include <QtTest>

#include <array>
#include <chrono>
#include <functional>

using namespace std::chrono_literals;
using namespace Qt::StringLiterals;
using namespace OCC;

class TestApplicationQuit : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;

    // Without the time limit, an ignored request to quit would block the test.
    static bool endsInTime(const std::function<void()> &runEventLoop)
    {
        auto isInTime = true;
        QTimer timeout;
        timeout.setSingleShot(true);
        timeout.callOnTimeout([&isInTime] {
            isInTime = false;
            QCoreApplication::exit();
        });
        timeout.start(5s);
        runEventLoop();
        return isInTime;
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
    }

    void init()
    {
        // Quitting turns native dialogs off, but each test has to start like a new client.
        QCoreApplication::setAttribute(Qt::AA_DontUseNativeDialogs, false);
    }

    void cleanup()
    {
        QFile::remove(ConfigFile{}.configFile());
    }

    void testQuitWhileMassDeletionQuestionIsOpen()
    {
        FolderMan::resetInstance();
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanupFolders = qScopeGuard([] {
            FolderMan::instance()->unloadAndDeleteAllFolders();
        });
        const auto folder = FolderMan::instance()->addFolder(&fakeFolder.accountState(), folderDefinition(fakeFolder.localPath()));
        QVERIFY(folder);

        auto isAnswered = false;
        Q_EMIT folder->syncEngine().aboutToRemoveAllFiles(SyncFileItem::Down, [&isAnswered](bool) {
            isAnswered = true;
        });
        QVERIFY(QApplication::activeModalWidget());

        QTimer::singleShot(0, qApp, &QCoreApplication::quit);
        QVERIFY(endsInTime(&QCoreApplication::exec));
        QVERIFY(!isAnswered);

        // Quitting ends native message boxes like this.
        const auto question = qobject_cast<QDialog *>(QApplication::activeModalWidget());
        QVERIFY(question);
        question->reject();
        QVERIFY(!isAnswered);
    }

    void testQuitWhileLegacyImportQuestionIsOpen()
    {
        QSettings legacyConfig{_configDir.filePath(u"owncloud.cfg"_s), QSettings::IniFormat};
        legacyConfig.setValue("clientVersion"_L1, u"2.11.0"_s);
        legacyConfig.setValue("Accounts/0/url"_L1, u"https://cloud.example.com"_s);
        legacyConfig.sync();
        // On macOS, the native question would wait for an answer before exec().
        QCoreApplication::setAttribute(Qt::AA_DontUseNativeDialogs);

        auto isQuestionOpen = false;
        QTimer::singleShot(0, qApp, [&isQuestionOpen] {
            isQuestionOpen = QApplication::activeModalWidget() != nullptr;
            // "nextcloud --quit" sends this message to the running client.
            QMetaObject::invokeMethod(qApp, "slotParseMessage", "MSG_PARSEOPTIONS:nextcloud|--quit"_ba);
        });
        auto result = AccountManager::AccountsRestoreFailure;
        // The client asks this question at start-up, before exec().
        QVERIFY(endsInTime([&result] {
            result = AccountManager::instance()->restore();
        }));
        QVERIFY(isQuestionOpen);
        QCOMPARE(result, AccountManager::AccountsNotFound);
        QVERIFY(AccountManager::instance()->accounts().isEmpty());
    }

    void testJournalRemovalGivesUpWhenQuitting()
    {
        const QObject context;
        auto isJournalGone = true;
        QTimer::singleShot(0, &context, [this, &isJournalGone] {
            QCoreApplication::quit();
            // A directory cannot be removed like a journal file.
            isJournalGone = FolderMan::ensureJournalGone(_configDir.path());
        });
        QVERIFY(endsInTime(&QCoreApplication::exec));
        QVERIFY(!isJournalGone);
    }
};

int main(int argc, char **argv)
{
    // With this option the application skips the start-up of the client.
    auto versionOption = "--version"_ba;
    auto applicationArguments = std::array<char *, 3>{argv[0], versionOption.data(), nullptr};
    auto applicationArgumentCount = 2;
    const Application application{applicationArgumentCount, applicationArguments.data()};
    TestApplicationQuit test;
    return QTest::qExec(&test, argc, argv);
}

#include "testapplicationquit.moc"
