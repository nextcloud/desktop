/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "logbrowser.h"

#include "configfile.h"
#include "logger.h"

#include <KZip>

#include <QAbstractButton>
#include <QApplication>
#include <QDir>
#include <QMessageBox>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

using namespace Qt::StringLiterals;

namespace OCC
{

class LogBrowserTestAccess
{
public:
    static void setDebugArchiveLocationPicker(LogBrowser &browser, LogBrowser::DebugArchiveLocationPicker picker)
    {
        browser._debugArchiveLocationPicker = std::move(picker);
    }
};

}

using namespace OCC;

class TestLogBrowser : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;

    void closeNextModalDialog(bool &dialogShown)
    {
        QMetaObject::invokeMethod(
            this,
            [&dialogShown] {
                if (const auto dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget())) {
                    dialogShown = true;
                    dialog->accept();
                }
            },
            Qt::QueuedConnection);
    }

    static void clickCreateDebugArchive(LogBrowser &browser)
    {
        const auto button = browser.findChild<QAbstractButton *>(u"debugArchiveButton"_s);
        QVERIFY(button);
        button->click();
    }

private Q_SLOTS:
    void initTestCase()
    {
        Q_INIT_RESOURCE(resources);
        QStandardPaths::setTestModeEnabled(true);
        QCoreApplication::setAttribute(Qt::AA_DontUseNativeDialogs);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
    }

    void chosenLocationReceivesTheArchive()
    {
        QTemporaryDir destinationDir;
        QVERIFY(destinationDir.isValid());
        const auto destination = destinationDir.filePath(u"debug.zip"_s);

        LogBrowser browser;
        LogBrowserTestAccess::setDebugArchiveLocationPicker(browser, [&destination](const auto &completion) {
            completion(destination);
        });

        auto confirmationShown = false;
        closeNextModalDialog(confirmationShown);
        clickCreateDebugArchive(browser);

        QVERIFY(confirmationShown);
        KZip zip(destination);
        QVERIFY(zip.open(QIODevice::ReadOnly));
        QVERIFY(zip.directory()->entry(u"_client_parameters.txt"_s));
        QVERIFY(zip.directory()->entry(u"_client_buildinfo.txt"_s));
    }

    void cancellingCreatesNoArchive()
    {
        QTemporaryDir destinationDir;
        QVERIFY(destinationDir.isValid());

        LogBrowser browser;
        LogBrowserTestAccess::setDebugArchiveLocationPicker(browser, [](const auto &completion) {
            completion({});
        });

        auto dialogShown = false;
        closeNextModalDialog(dialogShown);
        clickCreateDebugArchive(browser);
        QCoreApplication::sendPostedEvents(this, QEvent::MetaCall);

        QVERIFY(!dialogShown);
        QVERIFY(QDir(destinationDir.path()).isEmpty());
    }

    void completionAfterLogBrowserIsGoneIsIgnored()
    {
        QTemporaryDir destinationDir;
        QVERIFY(destinationDir.isValid());
        const auto destination = destinationDir.filePath(u"debug.zip"_s);

        std::function<void(const QString &)> pendingCompletion;
        {
            LogBrowser browser;
            LogBrowserTestAccess::setDebugArchiveLocationPicker(browser, [&pendingCompletion](auto completion) {
                pendingCompletion = std::move(completion);
            });
            clickCreateDebugArchive(browser);
        }
        QVERIFY(pendingCompletion);

        auto dialogShown = false;
        closeNextModalDialog(dialogShown);
        pendingCompletion(destination);
        QCoreApplication::sendPostedEvents(this, QEvent::MetaCall);

        QVERIFY(!dialogShown);
        QVERIFY(!QFile::exists(destination));
    }
};

QTEST_MAIN(TestLogBrowser)
#include "testlogbrowser.moc"
