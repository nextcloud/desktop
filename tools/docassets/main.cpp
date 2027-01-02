/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "application.h"
#include "arguments.h"
#include "capture.h"
#include "captureguard.h"
#include "cocoainitializer.h"
#include "exporter.h"
#include "iconexport.h"
#include "livecapture.h"
#include "liveprofile.h"
#include "logger.h"
#include "outputdirectory.h"
#include "setup.h"
#include "systray.h"
#include <QApplication>
#include <QDesktopServices>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QLoggingCategory>
#include <QQmlExtensionPlugin>
#include <QStandardPaths>
#include <QStyleHints>
#include <QTemporaryDir>
#include <vector>

Q_IMPORT_QML_PLUGIN(com_nextcloud_desktopclient_searchPlugin)
Q_IMPORT_QML_PLUGIN(com_nextcloud_desktopclient_sharingPlugin)

Q_LOGGING_CATEGORY(lcDocAssets, "nextcloud.docassets")

namespace OCC::DocAssets
{
namespace
{
using namespace Qt::StringLiterals;

void configureCapture(QApplication &application, CaptureGuard &guard)
{
    application.setQuitOnLastWindowClosed(false);
    application.setLayoutDirection(Qt::LeftToRight);
    application.styleHints()->setColorScheme(Qt::ColorScheme::Light);
    Logger::instance()->setLogFile(u"-"_s);
    Logger::instance()->setLogFlush(true);
    application.installEventFilter(&guard);
    QDesktopServices::setUrlHandler(u"https"_s, &guard, "consumeUrl");
    QDesktopServices::setUrlHandler(u"http"_s, &guard, "consumeUrl");
}

int runLiveCapture(const QString &executablePath, const QString &scenario, const QString &directory)
{
    QString error;
    if (captureFilename(scenario).isEmpty() || !QDir::isAbsolutePath(directory) || !QFileInfo(directory).isDir()) {
        qCritical() << "Invalid live capture scenario or staging directory";
        return 2;
    }
    const auto profile = savedDevProfile(&error);
    if (!profile) {
        qCritical().noquote() << error;
        return 2;
    }
    const QTemporaryDir configuration;
    if (!configuration.isValid() || !copyEnglishConfiguration(profile->directory, configuration.path()) || !prepareEnvironment(configuration.path())) {
        qCritical() << "Cannot prepare the English capture profile";
        return 1;
    }
    auto executable = QFile::encodeName(executablePath);
    auto confdirOption = "--confdir"_ba;
    auto profilePath = QFile::encodeName(configuration.path());
    auto applicationArguments = std::vector<char *>{executable.data(), confdirOption.data(), profilePath.data(), nullptr};
    auto applicationArgumentCount = static_cast<int>(applicationArguments.size() - 1);
    Application application(applicationArgumentCount, applicationArguments.data());
    CaptureGuard guard;
    configureCapture(application, guard);
    if (application.isRunning() || !application.gui()) {
        qCritical() << "The capture client could not start. Quit every other Nextcloud client instance first.";
        return 1;
    }
    auto skipped = false;
    if (!captureLiveScenario(application, *profile, scenario, directory, captureTimeoutMs, &error, &skipped)) {
        if (skipped) {
            qInfo().noquote() << "Skipped" << scenario << error;
            return captureSkippedExitCode;
        }
        qCritical().noquote() << scenario << error;
        return 1;
    }
    return 0;
}

int runOfflineCapture(const QString &scenario, const QString &directory)
{
    registerWizardTypes();
    QString error;
    if (!QDir::isAbsolutePath(directory) || !QDir(directory).exists() || !captureScenario(scenario, directory, captureTimeoutMs, &error)) {
        qCCritical(lcDocAssets).noquote() << scenario << error;
        return 1;
    }
    return 0;
}

void printOmissions()
{
    for (const auto &omission : captureOmissions()) {
        qCInfo(lcDocAssets).noquote() << "Omitted:" << omission;
    }
}

int runCatalogueExport(const QString &destination, bool createDownloadsDirectory)
{
    QString error;
    if (destination.isEmpty() || !QDir::isAbsolutePath(destination)) {
        qCCritical(lcDocAssets) << "Could not resolve an absolute output directory";
        return 2;
    }
    if (!savedDevProfile(&error)) {
        qCCritical(lcDocAssets).noquote() << error;
        return 2;
    }
    if (createDownloadsDirectory && !QDir().mkpath(QFileInfo(destination).absolutePath())) {
        qCCritical(lcDocAssets) << "Cannot create Downloads directory";
        return 1;
    }
    printOmissions();
    if (!exportCatalogue(QCoreApplication::applicationFilePath(), destination, captureScenarios(), &error, captureTimeoutMs + workerStartupTimeoutMs, true)) {
        qCCritical(lcDocAssets).noquote() << error;
        return 1;
    }
    const auto screenshots = QDir(destination).entryList({QStringLiteral("*.png")}, QDir::Files).size() - statusIconSources().size();
    qCInfo(lcDocAssets).noquote() << "Exported" << screenshots << "screenshots and" << statusIconSources().size() << "status and tray icons (PNGs) to"
                                  << destination;
    return 0;
}

int runCatalogue(const QStringList &arguments)
{
    if (arguments.size() == 2 && arguments.at(1) == QStringLiteral("--list")) {
        for (const auto &scenario : captureScenarios()) {
            qCInfo(lcDocAssets).noquote() << scenario;
        }
        printOmissions();
        return 0;
    }
    if (arguments.size() == 2 && arguments.at(1) == QStringLiteral("--help")) {
        qCInfo(lcDocAssets) << "Usage: DocAssetsCapture [--output /absolute/new/folder]. Default: a new folder in Downloads.";
        return 0;
    }
    if (arguments.size() == 1) {
        return runCatalogueExport(downloadsExportDirectory(), true);
    }
    if (arguments.size() == 3 && arguments.at(1) == u"--output"_s) {
        return runCatalogueExport(arguments.at(2), false);
    }
    qCCritical(lcDocAssets) << "Usage: DocAssetsCapture [--output /absolute/new/folder]";
    return 2;
}

bool isCaptureWorker(const QStringList &arguments)
{
    constexpr auto workerArgumentCount = 4;
    return arguments.size() == workerArgumentCount && arguments.at(1) == u"--capture-worker"_s;
}
}
}

int main(int argc, char **argv)
{
    using namespace OCC::DocAssets;
    Q_INIT_RESOURCE(resources);
    Q_INIT_RESOURCE(theme);
    Q_INIT_RESOURCE(assistant);
    const OCC::Mac::CocoaInitializer cocoa;
    auto rawArguments = QStringList{};
    rawArguments.reserve(argc);
    for (auto index = 0; index < argc; ++index) {
        rawArguments.append(QString::fromLocal8Bit(argv[index]));
    }
    QString error;
    const auto normalizedArguments = normalizedCaptureArguments(rawArguments, &error);
    if (!error.isEmpty()) {
        qCritical().noquote() << error;
        return 2;
    }
    if (normalizedArguments.size() == 2 && normalizedArguments.at(1) == QStringLiteral("--check-platform")) {
        const QApplication application(argc, argv);
        // Exercise the macOS API that aborts when the runner is outside an app bundle.
        OCC::setUserNotificationCenterDelegate();
        return 0;
    }
    if (isCaptureWorker(normalizedArguments) && scenarioUsesLiveProfile(normalizedArguments.at(2))) {
        return runLiveCapture(normalizedArguments.first(), normalizedArguments.at(2), normalizedArguments.at(3));
    }

    const QTemporaryDir configuration;
    if (!configuration.isValid() || !prepareEnvironment(configuration.path())) {
        qCCritical(lcDocAssets) << "Cannot create temporary capture configuration";
        return 1;
    }
    QStandardPaths::setTestModeEnabled(true);
    QApplication app(argc, argv);
    app.setOrganizationName(QStringLiteral("NextcloudDocAssets"));
    app.setApplicationName(QStringLiteral("DocAssetsCapture"));
    const auto arguments = normalizedCaptureArguments(app.arguments(), &error);
    if (!error.isEmpty()) {
        qCCritical(lcDocAssets) << error;
        return 2;
    }
    CaptureGuard guard;
    configureCapture(app, guard);
    if (isCaptureWorker(arguments)) {
        return runOfflineCapture(arguments.at(2), arguments.at(3));
    }
    return runCatalogue(arguments);
}
