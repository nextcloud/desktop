/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "arguments.h"
#include "capture.h"
#include "catalogue.h"
#include "cocoainitializer.h"
#include "exporter.h"
#include "iconexport.h"
#include "liveprofile.h"
#include "setup.h"
#include "sharing/sharingconstants.h"
#include "sharingsource.h"
#include "theme.h"

#include <QApplication>
#include <QDir>
#include <QFile>
#include <QImage>
#include <QImageReader>
#include <QJsonArray>
#include <QJsonObject>
#include <QProcess>
#include <QProcessEnvironment>
#include <QSet>
#include <QSettings>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

using namespace OCC;
using namespace OCC::DocAssets;

class TestCapture : public QObject
{
    Q_OBJECT

private:
    static void writeWorker(const QString &path, const QByteArray &body)
    {
        using namespace Qt::StringLiterals;
        QFile worker(path);
        QVERIFY(worker.open(QIODevice::WriteOnly));
        const auto script = "#!/bin/sh\n"_ba + body + '\n';
        QCOMPARE(worker.write(script), script.size());
        worker.close();
        QVERIFY(worker.setPermissions(QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner));
    }

private Q_SLOTS:
    void englishConfiguration_data()
    {
        QTest::addColumn<QString>("language");
        QTest::newRow("system default") << QString{};
        QTest::newRow("explicit German") << QString::fromUtf8("de_DE");
    }

    void englishConfiguration()
    {
        using namespace Qt::StringLiterals;
        QFETCH(QString, language);
        QTemporaryDir source;
        QTemporaryDir destination;
        QVERIFY(source.isValid() && destination.isValid());
        const auto name = Theme::instance()->configFileName();
        QVERIFY(!copyEnglishConfiguration(source.path(), destination.path()));
        auto original = QSettings(source.filePath(name), QSettings::IniFormat);
        original.setValue("Accounts/0/url"_L1, u"https://cloud.example.com"_s);
        original.setValue("Accounts/removed/version"_L1, 1);
        original.setValue("Accounts/0/user"_L1, u"alex"_s);
        if (!language.isEmpty()) {
            original.setValue("language"_L1, language);
        }
        original.sync();
        QVERIFY(copyEnglishConfiguration(source.path(), destination.path()));
        const auto capture = QSettings(destination.filePath(name), QSettings::IniFormat);
        QVERIFY(!capture.contains("Accounts/removed/version"_L1));
        QVERIFY(original.contains("Accounts/removed/version"_L1));
        QCOMPARE(capture.value("language"_L1).toString(), u"en"_s);
        QCOMPARE(capture.value("Accounts/0/user"_L1).toString(), u"alex"_s);
        QCOMPARE(original.value("language"_L1).toString(), language);
        QVERIFY(!copyEnglishConfiguration(source.path(), destination.path()));
    }

    void unsupportedAssistantDoesNotFailExport()
    {
        QTemporaryDir directory;
        QVERIFY(directory.isValid());
        const auto executable = directory.filePath(QStringLiteral("skip-worker"));
        writeWorker(executable, QByteArray("exit ") + QByteArray::number(captureSkippedExitCode));
        QString error;
        const auto output = directory.filePath(QStringLiteral("export"));
        QVERIFY2(exportCatalogue(executable, output, {QStringLiteral("assistant-chat")}, &error, workerStartupTimeoutMs, true), qPrintable(error));
        QVERIFY(!QFileInfo::exists(QDir(output).filePath(QStringLiteral("assistant-chat.png"))));
        QCOMPARE(QDir(output).entryList({QStringLiteral("*.png")}, QDir::Files).size(), statusIconSources().size());
        QVERIFY(!exportCatalogue(executable, directory.filePath(QStringLiteral("required")), {QStringLiteral("sharing-overview")}, &error));
        QVERIFY(error.contains(QStringLiteral("worker failed")));
    }

    void partialExportRetainsOnlySuccessfulCaptures()
    {
        using namespace Qt::StringLiterals;
        const QTemporaryDir directory;
        QVERIFY(directory.isValid());
        const auto executable = directory.filePath(u"worker"_s);
        writeWorker(executable, R"(cp "$0.png" "$3/$2.png" && test "$2" = wizard-server)"_ba);
        auto fixture = QImage(1, 1, QImage::Format_RGB32);
        fixture.fill(Qt::blue);
        QVERIFY(fixture.save(executable + u".png"_s));

        const auto output = directory.filePath(u"export"_s);
        const auto scenarios = QStringList{u"wizard-browser-auth"_s, u"wizard-server"_s};
        QString error;
        QVERIFY(!exportCatalogue(executable, output, scenarios, &error));
        QVERIFY(error.contains(u"wizard-browser-auth: worker failed"_s));
        QVERIFY(!QFileInfo::exists(output));
        const auto folders = QDir(directory.path()).entryList(QDir::Dirs | QDir::Hidden | QDir::NoDotAndDotDot);
        QCOMPARE(folders.size(), 1);
        QVERIFY(folders.first().startsWith(u"export-incomplete-"_s));
        const auto partial = QDir(directory.filePath(folders.first()));
        QVERIFY(error.contains(partial.path()));
        const auto name = u"wizard-server.png"_s;
        QCOMPARE(partial.entryList(QDir::Files), QStringList{name});
        QCOMPARE(QImage(partial.filePath(name)), fixture);
    }

    void failedWorkerLeavesNoExport_data()
    {
        using namespace Qt::StringLiterals;
        QTest::addColumn<QByteArray>("body");
        QTest::addColumn<int>("timeoutMs");
        QTest::addColumn<QString>("diagnostic");

        constexpr auto immediateTimeoutMs = 0;
        constexpr auto workerDelaySeconds = 1;
        const auto slowWorker = "exec sleep "_ba + QByteArray::number(workerDelaySeconds);
        QTest::newRow("timeout") << slowWorker << immediateTimeoutMs << u"worker timed out"_s;
        QTest::newRow("invalid PNG") << R"(echo broken > "$3/$2.png")"_ba << workerStartupTimeoutMs << u"missing or invalid PNG"_s;
    }

    void failedWorkerLeavesNoExport()
    {
        using namespace Qt::StringLiterals;
        QFETCH(const QByteArray, body);
        QFETCH(const int, timeoutMs);
        QFETCH(const QString, diagnostic);
        const QTemporaryDir directory;
        QVERIFY(directory.isValid());
        const auto executable = directory.filePath(u"worker"_s);
        writeWorker(executable, body);
        QString error;
        const auto output = directory.filePath(u"export"_s);
        QVERIFY(!exportCatalogue(executable, output, {u"wizard-server"_s}, &error, timeoutMs));
        QVERIFY2(error.contains(u"wizard-server: "_s + diagnostic), qPrintable(error));
        QVERIFY(QDir(directory.path()).entryList(QDir::Dirs | QDir::Hidden | QDir::NoDotAndDotDot).isEmpty());
    }

    void sharingSourceDoesNotRequireClassicSync()
    {
        const auto source = QJsonObject{
            {QStringLiteral("class"), QString(Gui::Sharing::SourceTypeClasses::node)},
            {QStringLiteral("value"), QStringLiteral("42")},
            {QStringLiteral("display_name"), QStringLiteral("Nextcloud.png")},
        };
        const auto share = QJsonObject{{QStringLiteral("id"), QStringLiteral("share-1")}, {QStringLiteral("sources"), QJsonArray{source}}};
        const auto response = QJsonDocument(QJsonObject{
            {QStringLiteral("ocs"), QJsonObject{{QStringLiteral("data"), QJsonArray{share}}}},
        });
        QString error;
        const auto properties = sharingSourceProperties(response, &error);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QCOMPARE(properties.value(QStringLiteral("fileId")).toString(), QStringLiteral("42"));
        QCOMPARE(properties.value(QStringLiteral("shortLocalPath")).toString(), QStringLiteral("Nextcloud.png"));
        QVERIFY(!properties.contains(QStringLiteral("localPath")));
        QVERIFY(sharingSourceProperties(QJsonDocument(QJsonObject{}), &error).isEmpty());
        QVERIFY(error.contains(QStringLiteral("invalid")));
        auto malformedShare = share;
        auto malformedSource = source;
        malformedSource.insert(QStringLiteral("display_name"), QStringLiteral("Other.png"));
        malformedShare.insert(QStringLiteral("sources"), QJsonArray{malformedSource});
        const auto wrongName = QJsonDocument(QJsonObject{
            {QStringLiteral("ocs"), QJsonObject{{QStringLiteral("data"), QJsonArray{malformedShare}}}},
        });
        QVERIFY(sharingSourceProperties(wrongName, &error).isEmpty());
        malformedSource = source;
        malformedSource.remove(QStringLiteral("value"));
        malformedShare.insert(QStringLiteral("sources"), QJsonArray{malformedSource});
        const auto missingFileId = QJsonDocument(QJsonObject{
            {QStringLiteral("ocs"), QJsonObject{{QStringLiteral("data"), QJsonArray{malformedShare}}}},
        });
        QVERIFY(sharingSourceProperties(missingFileId, &error).isEmpty());
        QVERIFY(!error.isEmpty());
        const auto emptyList = QJsonDocument(QJsonObject{
            {QStringLiteral("ocs"), QJsonObject{{QStringLiteral("data"), QJsonArray{}}}},
        });
        QVERIFY(sharingSourceProperties(emptyList, &error).isEmpty());
        QVERIFY(!error.isEmpty());
    }

    void bundledRunnerInitializesNotifications()
    {
        QProcess worker;
        worker.start(QString::fromUtf8(DOC_ASSETS_EXECUTABLE), {QStringLiteral("--check-platform")});
        QVERIFY(worker.waitForStarted());
        QVERIFY(worker.waitForFinished());
        const auto diagnostics = worker.readAllStandardError();
        QVERIFY2(worker.exitStatus() == QProcess::NormalExit, diagnostics.constData());
        QVERIFY2(worker.exitCode() == 0, diagnostics.constData());
    }

    void nativeStyleWarningDoesNotAbort()
    {
        QQmlError warning;
        warning.setMessageType(QtWarningMsg);
        warning.setUrl(QUrl(QStringLiteral("qrc:/qml/src/gui/wizard/qml/WizardTextField.qml")));
        warning.setDescription(QStringLiteral("The current style does not support customization of this control (property: \"background\" item:"));
        QString error;
        recordQmlWarnings({warning}, &error);
        QVERIFY(error.isEmpty());

        warning.setUrl(QUrl(QStringLiteral("qrc:/unexpected.qml")));
        recordQmlWarnings({warning}, &error);
        QCOMPARE(error, warning.toString());
    }

    void nativeLauncherArgumentsAreRemoved()
    {
        QString error;
        QCOMPARE(normalizedCaptureArguments({QStringLiteral("capture"),
                                             QStringLiteral("-ApplePersistenceIgnoreState"),
                                             QStringLiteral("YES"),
                                             QStringLiteral("--output"),
                                             QStringLiteral("/tmp/new folder")},
                                            &error),
                 (QStringList{QStringLiteral("capture"), QStringLiteral("--output"), QStringLiteral("/tmp/new folder")}));
        QVERIFY(error.isEmpty());
    }

    void liveProfileReadsExistingClientConfiguration()
    {
        QTemporaryDir directory;
        QVERIFY(directory.isValid());
        const auto path = directory.filePath(QStringLiteral("nextclouddev.cfg"));
        QString error;
        QVERIFY(!liveProfileFromConfig(path, &error));
        QSettings settings(path, QSettings::IniFormat);
        using namespace Qt::StringLiterals;
        settings.setValue("Accounts/removed/dav_user"_L1, u"former"_s);
        settings.setValue("Accounts/unused/Folders/1/localPath"_L1, u"/tmp/unused"_s);
        settings.sync();
        QVERIFY(!liveProfileFromConfig(path, &error));
        QVERIFY(error.contains("exactly one"_L1));

        settings.setValue(QStringLiteral("Accounts/test/url"), QStringLiteral("https://cloud.example.com"));
        settings.setValue(QStringLiteral("Accounts/test/dav_user"), QStringLiteral("documentation"));
        settings.sync();
        const auto profile = liveProfileFromConfig(path, &error);
        QVERIFY2(profile.has_value(), qPrintable(error));
        QCOMPARE(profile->serverUrl, QUrl(QStringLiteral("https://cloud.example.com")));
        QCOMPARE(profile->user, QStringLiteral("documentation"));
        QCOMPARE(profile->directory, directory.path());
        QCOMPARE(profile->searchTerm, u"Nextcloud"_s);

        settings.setValue(QStringLiteral("Accounts/test/url"), QStringLiteral("file:///tmp/test"));
        settings.sync();
        QVERIFY(!liveProfileFromConfig(path, &error));
        settings.setValue(QStringLiteral("Accounts/test/url"), QStringLiteral("https://cloud.example.com"));
        settings.setValue(QStringLiteral("Accounts/second/url"), QStringLiteral("https://other.example.com"));
        settings.sync();
        QVERIFY(!liveProfileFromConfig(path, &error));
        QVERIFY(error.contains(QStringLiteral("exactly one")));
    }

    void accountMustMatchDedicatedProfile()
    {
        const auto account = Account::create();
        account->setUrl(QUrl(QStringLiteral("https://cloud.example.com/nextcloud")));
        account->setDavUser(QStringLiteral("documentation"));
        const auto profile = LiveProfile{QStringLiteral("/tmp/profile"),
                                         QUrl(QStringLiteral("https://cloud.example.com/nextcloud/")),
                                         QStringLiteral("documentation"),
                                         QStringLiteral("Nextcloud")};
        QString error;
        QVERIFY(accountMatchesProfile(account.data(), profile, &error));
        auto wrongServer = profile;
        wrongServer.serverUrl = QUrl(QStringLiteral("https://personal.example.com"));
        QVERIFY(!accountMatchesProfile(account.data(), wrongServer, &error));
        QVERIFY(error.contains(QStringLiteral("server mismatch")));
        auto wrongUser = profile;
        wrongUser.user = QStringLiteral("personal-user");
        QVERIFY(!accountMatchesProfile(account.data(), wrongUser, &error));
        QVERIFY(error.contains(QStringLiteral("user mismatch")));
    }

    void onlyWizardScenariosUseFixtures()
    {
        QVERIFY(!scenarioUsesLiveProfile(QStringLiteral("wizard-server")));
        QVERIFY(scenarioUsesLiveProfile(QStringLiteral("settings-general")));
        QVERIFY(scenarioUsesLiveProfile(QStringLiteral("search-results")));
    }

    void wizardCaptureUsesProductionWindow()
    {
        QTemporaryDir directory;
        QVERIFY(directory.isValid());
        QString error;
        QVERIFY2(captureScenario(QStringLiteral("wizard-server"), directory.path(), captureTimeoutMs, &error), qPrintable(error));
        const auto image = QImageReader(directory.filePath(QStringLiteral("wizard-server.png")), "PNG").read();
        QVERIFY(!image.isNull());
        QVERIFY(image.width() > 0);
        QVERIFY(image.height() > 0);
    }

    void productionIconsAreRenderedAsPng()
    {
        QTemporaryDir directory;
        QString error;
        const auto sources = statusIconSources();
        QCOMPARE(sources.size(), 18);
        QVERIFY2(exportIcons(directory.path(), sources, &error), qPrintable(error));
        const auto names = iconFilenames(sources);
        QCOMPARE(QSet<QString>(names.begin(), names.end()).size(), names.size());
        for (const auto &name : names) {
            const auto image = QImageReader(directory.filePath(name), "PNG").read();
            QVERIFY2(!image.isNull(), qPrintable(name));
            QCOMPARE(image.size(), QSize(256, 256));
        }
    }
};

int main(int argc, char **argv)
{
    Q_INIT_RESOURCE(resources);
    Q_INIT_RESOURCE(theme);
    Q_INIT_RESOURCE(assistant);
    OCC::Mac::CocoaInitializer cocoa;
    QTemporaryDir configuration;
    if (!configuration.isValid() || !prepareEnvironment(configuration.path())) {
        return 1;
    }
    QStandardPaths::setTestModeEnabled(true);
    QApplication application(argc, argv);
    application.setOrganizationName(QStringLiteral("NextcloudDocAssetsTest"));
    application.setApplicationName(QStringLiteral("DocAssetsCaptureTest"));
    application.setQuitOnLastWindowClosed(false);
    registerWizardTypes();
    TestCapture test;
    return QTest::qExec(&test, argc, argv);
}

#include "testcapture.moc"
