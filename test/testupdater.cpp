/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud, Inc.
 * SPDX-License-Identifier: CC0-1.0
 * 
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>

#include "common/filesystembase.h"
#include "config.h"
#include "configfile.h"
#include "filesystem.h"
#include "logger.h"
#include "updater/installersignature.h"
#include "updater/ocupdater.h"
#include "updater/updater.h"

using namespace Qt::StringLiterals;

#ifdef HAVE_QHTTPSERVER
#include <QHttpServer>
#include <QTcpServer>
#endif

using namespace OCC;

namespace
{

const auto installerFileName = "Nextcloud-600.0.0-x64.msi"_L1;
const auto rejectedInstallerStatus = "could not be verified"_L1;

bool writeFile(const QString &path, const QByteArray &contents)
{
    QFile f(path);
    return f.open(QIODevice::WriteOnly) && f.write(contents) == contents.size();
}

// Writes an update info file offering version 600.0.0 from installerUrl and returns its URL
QUrl writeUpdateInfo(const QString &directory, const QUrl &installerUrl)
{
    const auto updateInfoPath = FileSystem::joinPath(directory, "updateinfo.xml"_L1);
    auto xml = "<?xml version=\"1.0\"?>\n<owncloudclient><version>600.0.0</version><versionstring>Nextcloud Client 600.0.0</versionstring><downloadurl>"_ba;
    xml.append(installerUrl.toEncoded());
    xml.append("</downloadurl><web>https://nextcloud.com/install</web></owncloudclient>"_ba);
    return writeFile(updateInfoPath, xml) ? QUrl::fromLocalFile(updateInfoPath) : QUrl();
}

InstallerSignature signatureFrom(InstallerSignature::Status status, const QString &signerName)
{
    auto signature = InstallerSignature{};
    signature.status = status;
    signature.signerName = signerName;
    return signature;
}

}

class TestUpdater : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testVersionToInt()
    {
        qint64 lowVersion = Updater::Helper::versionToInt(1,2,80,3000);
        QCOMPARE(Updater::Helper::stringVersionToInt("1.2.80.3000"), lowVersion);

        qint64 highVersion = Updater::Helper::versionToInt(99,2,80,3000);
        qint64 currVersion = Updater::Helper::currentVersionToInt();
        QVERIFY(currVersion > 0);
        QVERIFY(currVersion > lowVersion);
        QVERIFY(currVersion < highVersion);
    }

    void testUpdateCheckGating_data()
    {
        QTest::addColumn<bool>("userInitiated");
        QTest::addColumn<bool>("skipUpdateCheck");
        QTest::addColumn<bool>("autoUpdateCheck");
        QTest::addColumn<bool>("allowed");

        QTest::newRow("skip blocks a user check") << true << true << true << false;
        QTest::newRow("skip blocks a background check") << false << true << true << false;
        QTest::newRow("user check allowed with auto off") << true << false << false << true;
        QTest::newRow("user check allowed with auto on") << true << false << true << true;
        QTest::newRow("background allowed with auto on") << false << false << true << true;
        QTest::newRow("background blocked with auto off") << false << false << false << false;
    }

    void testUpdateCheckGating()
    {
        QFETCH(bool, userInitiated);
        QFETCH(bool, skipUpdateCheck);
        QFETCH(bool, autoUpdateCheck);
        QFETCH(bool, allowed);

        QCOMPARE(Updater::updateCheckAllowed(userInitiated, skipUpdateCheck, autoUpdateCheck), allowed);
    }

    // Reproduces #7009: on the first start of a newly installed version the
    // leftover installer must be gone. Application::configVersionMigration()
    // (src/gui/application.cpp:161-164) drops the Updater/* keys before
    // main() calls handleStartup() (src/gui/main.cpp:104 vs 142), so the
    // cleanup in NSISUpdater::handleStartup() never sees the artifact.
    void testLeftoverInstallerIsRemovedAfterVersionChange()
    {
        QTemporaryDir tempDir;
        QVERIFY(tempDir.isValid());
        QVERIFY(ConfigFile::setConfDir(tempDir.path()));

        ConfigFile cfg;

        // a previous run downloaded an installer and msiexec left its log behind
        const auto installer = FileSystem::joinPath(cfg.configPath(), "Nextcloud-1.0.0-x64.msi"_L1);
        const auto msiLog = FileSystem::joinPath(cfg.configPath(), "msi.log"_L1);
        QVERIFY(writeFile(installer, "this would be the installer"_ba));
        QVERIFY(writeFile(msiLog, "this would be the msiexec log"_ba));

        {
            QSettings settings(cfg.configFile(), QSettings::IniFormat);
            settings.setValue("Updater/updateAvailable"_L1, installer);
            settings.setValue("Updater/updateTargetVersion"_L1, "1.0.0"_L1);
            settings.setValue("Updater/updateTargetVersionString"_L1, "1.0.0"_L1);
            settings.setValue("Updater/autoUpdateAttempted"_L1, true);
            settings.sync();
        }

        // the update was installed: the running binary is newer than the target
        QVERIFY(Updater::Helper::currentVersionToInt() > Updater::Helper::stringVersionToInt("1.0.0"_L1));

        // what Application::configVersionMigration() does on that very first
        // start, before the updater gets a chance to look at its own state
        cfg.setClientVersionString("1.0.0"_L1);
        cfg.cleanUpdaterConfiguration();

        NSISUpdater updater(QUrl("http://localhost:1/updateinfo.xml"_L1));
        updater.handleStartup();

        QVERIFY(!QFileInfo::exists(installer));
        QVERIFY(!QFileInfo::exists(msiLog));
    }

    void testInstallerAcceptance_data()
    {
        QTest::addColumn<InstallerSignature::Status>("status");
        QTest::addColumn<QString>("signerName");
        QTest::addColumn<QString>("expectedSigner");
        QTest::addColumn<bool>("accepted");

        const auto publisher = u"Nextcloud GmbH"_s;
        QTest::newRow("trusted, expected signer") << InstallerSignature::Status::Trusted << publisher << publisher << true;
        QTest::newRow("trusted, other signer") << InstallerSignature::Status::Trusted << u"Example Corp"_s << publisher << false;
        QTest::newRow("trusted, signer differs in case") << InstallerSignature::Status::Trusted << u"nextcloud gmbh"_s << publisher << false;
        QTest::newRow("trusted, signer extends the expected name") << InstallerSignature::Status::Trusted << u"Nextcloud GmbH Ltd"_s << publisher << false;
        QTest::newRow("trusted, no signer name") << InstallerSignature::Status::Trusted << QString() << publisher << false;
        QTest::newRow("trusted, no expected signer") << InstallerSignature::Status::Trusted << QString() << QString() << false;
        QTest::newRow("untrusted, expected signer") << InstallerSignature::Status::Untrusted << publisher << publisher << false;
        QTest::newRow("unsigned") << InstallerSignature::Status::Unsigned << QString() << publisher << false;
    }

    void testInstallerAcceptance()
    {
        QFETCH(InstallerSignature::Status, status);
        QFETCH(QString, signerName);
        QFETCH(QString, expectedSigner);
        QFETCH(bool, accepted);

        QCOMPARE(isAcceptedInstaller(signatureFrom(status, signerName), expectedSigner), accepted);
    }

    void testDownloadedInstallerVerification_data()
    {
        QTest::addColumn<InstallerSignature::Status>("status");
        QTest::addColumn<QString>("signerName");
        QTest::addColumn<bool>("accepted");

        const auto expectedSigner = QStringLiteral(APPLICATION_WINDOWS_UPDATE_SIGNER);
        QTest::newRow("signed by the expected publisher") << InstallerSignature::Status::Trusted << expectedSigner << true;
        QTest::newRow("signed by another publisher") << InstallerSignature::Status::Trusted << u"Example Corp"_s << false;
        QTest::newRow("untrusted signature") << InstallerSignature::Status::Untrusted << expectedSigner << false;
        QTest::newRow("unsigned") << InstallerSignature::Status::Unsigned << QString() << false;
    }

    void testDownloadedInstallerVerification()
    {
        QFETCH(InstallerSignature::Status, status);
        QFETCH(QString, signerName);
        QFETCH(bool, accepted);

        QTemporaryDir configDir;
        QTemporaryDir serverDir;
        QVERIFY(configDir.isValid() && serverDir.isValid());
        QVERIFY(ConfigFile::setConfDir(configDir.path()));

        const auto offeredInstaller = FileSystem::joinPath(serverDir.path(), installerFileName);
        QVERIFY(writeFile(offeredInstaller, "this would be the installer"_ba));
        const auto updateInfoUrl = writeUpdateInfo(serverDir.path(), QUrl::fromLocalFile(offeredInstaller));
        QVERIFY(updateInfoUrl.isValid());

        NSISUpdater updater(updateInfoUrl);
        QStringList checkedInstallers;
        updater.setInstallerSignatureReader([&](const QString &installerPath) {
            checkedInstallers.append(installerPath);
            return signatureFrom(status, signerName);
        });
        QSignalSpy announcementSpy(&updater, &OCUpdater::newUpdateAvailable);

        updater.checkForUpdate();
        QTRY_VERIFY(updater.downloadState() == OCUpdater::DownloadComplete || updater.downloadState() == OCUpdater::DownloadFailed);

        ConfigFile cfg;
        const auto downloadedInstaller = FileSystem::joinPath(cfg.configPath(), installerFileName);
        QCOMPARE(checkedInstallers.size(), 1);
        QCOMPARE(QDir::fromNativeSeparators(checkedInstallers.first()), QDir::fromNativeSeparators(downloadedInstaller));
        QCOMPARE(updater.downloadState(), accepted ? OCUpdater::DownloadComplete : OCUpdater::DownloadFailed);
        QCOMPARE(QFileInfo::exists(downloadedInstaller), accepted);

        QSettings settings(cfg.configFile(), QSettings::IniFormat);
        QCOMPARE(settings.value("Updater/updateAvailable"_L1).toString().isEmpty(), !accepted);

        QCOMPARE(announcementSpy.size(), 1);
        const auto announcement = announcementSpy.first().at(1).toString();
        QCOMPARE(announcement.contains(rejectedInstallerStatus), !accepted);
        QCOMPARE(updater.statusString().contains(rejectedInstallerStatus), !accepted);
    }

    void testInstallerInConfigDirIsVerified()
    {
        QTemporaryDir configDir;
        QTemporaryDir serverDir;
        QVERIFY(configDir.isValid() && serverDir.isValid());
        QVERIFY(ConfigFile::setConfDir(configDir.path()));

        // a file with the name of the offered installer is already in the config directory
        ConfigFile cfg;
        const auto existingInstaller = FileSystem::joinPath(cfg.configPath(), installerFileName);
        QVERIFY(writeFile(existingInstaller, "this is not the installer"_ba));

        const auto offeredInstaller = QUrl::fromLocalFile(FileSystem::joinPath(serverDir.path(), installerFileName));
        const auto updateInfoUrl = writeUpdateInfo(serverDir.path(), offeredInstaller);
        QVERIFY(updateInfoUrl.isValid());

        NSISUpdater updater(updateInfoUrl);
        QStringList checkedInstallers;
        updater.setInstallerSignatureReader([&](const QString &installerPath) {
            checkedInstallers.append(installerPath);
            return signatureFrom(InstallerSignature::Status::Unsigned, {});
        });

        updater.checkForUpdate();
        QTRY_COMPARE(updater.downloadState(), OCUpdater::DownloadFailed);

        QCOMPARE(checkedInstallers.size(), 1);
        QCOMPARE(QDir::fromNativeSeparators(checkedInstallers.first()), QDir::fromNativeSeparators(existingInstaller));
        QVERIFY(!QFileInfo::exists(existingInstaller));
    }

    void testMsiInstallerArguments_data()
    {
        QTest::addColumn<QString>("msiFile");
        QTest::addColumn<QString>("logFile");

        QTest::newRow("plain") << u"C:\\Users\\alice\\AppData\\Local\\Nextcloud\\Nextcloud-3.16.0-x64.msi"_s
                               << u"C:\\Users\\alice\\AppData\\Local\\Nextcloud\\msi.log"_s;
        QTest::newRow("spaces") << u"C:\\Users\\Alice Smith\\App Data\\Nextcloud-3.16.0-x64.msi"_s << u"C:\\Users\\Alice Smith\\App Data\\msi.log"_s;
        QTest::newRow("apostrophe") << u"C:\\Users\\O'Brien\\AppData\\Nextcloud-3.16.0-x64.msi"_s << u"C:\\Users\\O'Brien\\AppData\\msi.log"_s;
        // typographic single quotes (U+2018..U+201B), which PowerShell parses like '
        QTest::newRow("typographic quote") << u"C:\\Users\\O\u2019Brien\\AppData\\Nextcloud-3.16.0-x64.msi"_s
                                           << u"C:\\Users\\O\u2018Brien\u201B\\AppData\\msi.log"_s;
        QTest::newRow("non-ASCII") << u"C:\\Users\\J\u00FCrgen \u5C71\u7530\\AppData\\Nextcloud-3.16.0-x64.msi"_s
                                   << u"C:\\Users\\\u0421\u0435\u0440\u0433\u0435\u0439\\AppData\\msi.log"_s;
        QTest::newRow("shell metacharacters") << u"C:\\Users\\a&b;$(calc)`%TEMP%\\Nextcloud-3.16.0-x64.msi"_s << u"C:\\Users\\a&b;$(calc)`%TEMP%\\msi.log"_s;
    }

    void testMsiInstallerArguments()
    {
        QFETCH(QString, msiFile);
        QFETCH(QString, logFile);

        const auto arguments = OCUpdater::msiInstallerArguments(msiFile, logFile);

        // every path stays a single, unmodified argument: QProcess quotes it for CreateProcess
        const auto expected = QStringList{u"/i"_s, msiFile, u"/L*V"_s, logFile, u"NC_RELAUNCH_ON_FAILURE=1"_s};
        QCOMPARE(arguments, expected);
    }

    void testMsiInstallerArgumentsUseNativeSeparators()
    {
        const auto msiFile = u"C:/Users/Alice Smith/AppData/Local/Nextcloud/Nextcloud-3.16.0-x64.msi"_s;
        const auto logFile = u"C:/Users/Alice Smith/AppData/Local/Nextcloud/msi.log"_s;

        const auto arguments = OCUpdater::msiInstallerArguments(msiFile, logFile);

        QCOMPARE(arguments.size(), 5);
        QCOMPARE(arguments.at(1), QDir::toNativeSeparators(msiFile));
        QCOMPARE(arguments.at(3), QDir::toNativeSeparators(logFile));
#ifdef Q_OS_WIN
        QCOMPARE(arguments.at(1), u"C:\\Users\\Alice Smith\\AppData\\Local\\Nextcloud\\Nextcloud-3.16.0-x64.msi"_s);
#endif
    }

#ifdef HAVE_QHTTPSERVER
    void testUpdaterDownloadRedirect()
    {
        QTemporaryDir tempDir;
        ConfigFile::setConfDir(tempDir.path()); // we don't want to pollute the user's config file
        QVERIFY(tempDir.isValid());
        QDir dir(tempDir.path());

        // set up a download server that provides the version info and redirects the download request to e.g. some object storage
        QHttpServer httpServer;
        httpServer.route("/updateinfo.xml", [](const QHttpServerRequest &request, QHttpServerResponder &responder) -> void {
            auto downloadTarget = request.url();
            downloadTarget.setPath("/Nextcloud.msi");
            qInfo() << "redirecting to" << downloadTarget;

            QHttpHeaders headers;
            headers.append(QHttpHeaders::WellKnownHeader::ContentType, "application/xml"_ba);

            auto xmlResponse = "<?xml version=\"1.0\"?>\n<owncloudclient><version>600.0.0</version><versionstring>Nextcloud Client 600.0.0</versionstring><downloadurl>"_ba;
            xmlResponse.append(downloadTarget.toEncoded());
            xmlResponse.append("</downloadurl><web>https://nextcloud.com/install</web></owncloudclient>"_ba);

            responder.write(xmlResponse, headers);
        });
        httpServer.route("/Nextcloud.msi", [](QHttpServerResponder &responder) -> void {
            QHttpHeaders headers;
            headers.append(QHttpHeaders::WellKnownHeader::Location, "/storage/blob/42?signature=1234abcd&signatureVersion=2026-01-21"_ba);
            responder.write(""_ba, headers, QHttpServerResponder::StatusCode::Found);
        });

        bool redirectHit = false;
        httpServer.route("/storage/blob/42", [&redirectHit](QHttpServerResponder &responder) -> void {
            QHttpHeaders headers;
            headers.append(QHttpHeaders::WellKnownHeader::ContentType, "application/octet-stream"_ba);
            redirectHit = true;

            responder.write("This would be the installer"_ba, headers);
        });

        QTcpServer tcpServer;
        QVERIFY(tcpServer.listen(QHostAddress::LocalHost));
        QVERIFY(httpServer.bind(&tcpServer));
        const QString baseUrl = "http://%1:%2"_L1.arg(tcpServer.serverAddress().toString(), QString::number(tcpServer.serverPort()));
        qInfo() << "Listening on" << baseUrl;

        NSISUpdater updater(QUrl("%1/updateinfo.xml"_L1.arg(baseUrl)));
        updater.setInstallerSignatureReader([](const QString &) {
            return signatureFrom(InstallerSignature::Status::Trusted, QStringLiteral(APPLICATION_WINDOWS_UPDATE_SIGNER));
        });
        QSignalSpy downloadAvailableSpy(&updater, &OCUpdater::newUpdateAvailable);
        updater.checkForUpdate();
        downloadAvailableSpy.wait();
        QCOMPARE(downloadAvailableSpy.size(), 1);
        QVERIFY(redirectHit);

        ConfigFile cfg;
        QSettings settings(cfg.configFile(), QSettings::IniFormat);
        const auto downloadedUpdateFilePath = settings.value("Updater/updateAvailable"_L1).toString(); // anonymous const in ocupdater.cpp
        const auto expectedUpdateFilePath = FileSystem::joinPath(cfg.configPath(), "Nextcloud.msi");
        QCOMPARE(QDir::fromNativeSeparators(downloadedUpdateFilePath), QDir::fromNativeSeparators(expectedUpdateFilePath));
        QFile updateFile(expectedUpdateFilePath);
        QVERIFY(updateFile.open(QIODevice::ReadOnly));
        const auto updateContents = updateFile.readAll();
        updateFile.close();
        QCOMPARE(updateContents, "This would be the installer"_ba);
    }
#endif

    // Last test: without verification slotStartInstaller() would start the installer and quit the application.
    void testStartInstallerRejectsUnverifiedInstaller()
    {
        QTemporaryDir configDir;
        QVERIFY(configDir.isValid());
        QVERIFY(ConfigFile::setConfDir(configDir.path()));

        ConfigFile cfg;
        const auto installer = FileSystem::joinPath(cfg.configPath(), installerFileName);
        QVERIFY(writeFile(installer, "this would be the installer"_ba));
        {
            QSettings settings(cfg.configFile(), QSettings::IniFormat);
            settings.setValue("Updater/updateAvailable"_L1, installer);
            settings.sync();
        }

        NSISUpdater updater(QUrl("http://localhost:1/updateinfo.xml"_L1));
        QStringList checkedInstallers;
        updater.setInstallerSignatureReader([&](const QString &installerPath) {
            checkedInstallers.append(installerPath);
            return signatureFrom(InstallerSignature::Status::Trusted, u"Example Corp"_s);
        });

        updater.slotStartInstaller();

        QCOMPARE(checkedInstallers, QStringList{installer});
        QCOMPARE(updater.downloadState(), OCUpdater::DownloadFailed);
        QVERIFY(!QFileInfo::exists(installer));
        QSettings settings(cfg.configFile(), QSettings::IniFormat);
        QVERIFY(!settings.value("Updater/autoUpdateAttempted"_L1, false).toBool());
    }
};

QTEST_GUILESS_MAIN(TestUpdater)
#include "testupdater.moc"
