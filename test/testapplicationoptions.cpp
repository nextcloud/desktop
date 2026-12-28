/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "application.h"
#include "configfile.h"
#include "linuxsingleapplication.h"
#include "socketapi/socketapi.h"

#include <QDir>
#include <QFile>
#include <QProcess>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

using namespace Qt::StringLiterals;

class TestApplicationOptions : public QObject
{
    Q_OBJECT

    static constexpr auto processTimeoutMs = 10000;
    const QDir _temporaryRoot = QDir::temp();

    static void setupEnvironment(const QTemporaryDir &directory)
    {
        QStandardPaths::setTestModeEnabled(true);
        const auto path = QFile::encodeName(directory.path());
        qputenv("HOME", path);
        qputenv("TMPDIR", path);
        qputenv("XDG_RUNTIME_DIR", path);
        qputenv("XDG_STATE_HOME", path);
    }

private Q_SLOTS:
    void configDirectoryIsStartupOnly()
    {
        const auto temporaryDir = QTemporaryDir(_temporaryRoot.filePath(u"nc-opt-XXXXXX"_s));
        QVERIFY(temporaryDir.isValid());
        setupEnvironment(temporaryDir);

        const auto root = QDir(temporaryDir.path());
        const auto original = root.filePath(u"original|profile"_s);
        const auto split = root.filePath(u"split"_s);
        const auto inlineValue = root.filePath(u"inline"_s);
        const auto logPath = root.filePath(u"test.log"_s);
        // --version skips normal GUI and account setup.
        auto startup = QList<QByteArray>{"nextcloud", "--confdir", QFile::encodeName(original), "--logfile", QFile::encodeName(logPath), "--version"};
        QList<char *> argv;
        for (auto &argument : startup) {
            argv.append(argument.data());
        }
        argv.append(nullptr);
        auto argc = static_cast<int>(startup.size());
        auto application = OCC::Application(argc, argv.data());
        QVERIFY(application.versionOnly());
        QVERIFY(!application.isRunning());
        QCOMPARE(QDir::cleanPath(OCC::ConfigFile().configPath()), original);

        const auto forwardedOptions = QList<QStringList>{
            {u"--confdir"_s, split},
            {u"--confdir="_s + inlineValue},
            {u"--confdir="_s},
            {u"--confdir"_s, u"--debug"_s},
        };
        for (const auto &options : forwardedOptions) {
            const auto message = (u"MSG_PARSEOPTIONS:nextcloud|"_s + options.join(u'|')).toLatin1();
            QVERIFY(QMetaObject::invokeMethod(&application, "slotParseMessage", Qt::DirectConnection, Q_ARG(QByteArray, message)));
            QCOMPARE(QDir::cleanPath(OCC::ConfigFile().configPath()), original);
            QVERIFY(!QFile::exists(split));
            QVERIFY(!QFile::exists(inlineValue));
        }
        // Skipping the missing value must leave the next option available.
        QVERIFY(application.debugMode());

        // A secondary with an explicit profile must exit without creating it or forwarding --quit.
        const auto rejectedDirectory = root.filePath(u"rejected"_s);
        auto environment = QProcessEnvironment::systemEnvironment();
        environment.insert(u"XDG_STATE_HOME"_s, root.filePath(u"child-state"_s));
        environment.insert(u"XDG_CONFIG_HOME"_s, root.filePath(u"child-config"_s));
        environment.insert(u"XDG_DATA_HOME"_s, root.filePath(u"child-data"_s));
        auto secondary = QProcess();
        secondary.setProcessEnvironment(environment);
        secondary.start(QLatin1String(NEXTCLOUD_EXECUTABLE_PATH), {u"--confdir"_s, rejectedDirectory, u"--quit"_s});
        QVERIFY2(secondary.waitForFinished(processTimeoutMs), qPrintable(secondary.errorString()));
        QCOMPARE(secondary.exitStatus(), QProcess::NormalExit);
        QCOMPARE(secondary.exitCode(), 1);
        QVERIFY(secondary.readAllStandardError().contains("Quit the running desktop client before using --confdir"));
        QVERIFY(!QFile::exists(rejectedDirectory));
    }

    void forwardToMatchingProfile_data()
    {
        QTest::addColumn<QStringList>("options");
        QTest::addColumn<bool>("matches");
        QTest::newRow("same-profile") << QStringList{u"--confdir"_s, u"primary|home/"_s + QLatin1String(APPLICATION_NAME), u"--quit"_s} << true;
        QTest::newRow("alias") << QStringList{u"--confdir=alias"_s, u"--quit"_s} << true;
        QTest::newRow("other-config-home") << QStringList{u"--pause"_s} << false;
    }

    void forwardToMatchingProfile()
    {
        QFETCH(QStringList, options);
        QFETCH(bool, matches);
        auto argc = 1;
        char name[] = "nextcloud";
        char *argv[] = {name, nullptr};
        auto application = QCoreApplication(argc, argv);
        const auto temporaryDir = QTemporaryDir(_temporaryRoot.filePath(u"nc-opt-XXXXXX"_s));
        QVERIFY(temporaryDir.isValid());
        const auto root = QDir(temporaryDir.path());
        const auto profile = root.filePath(u"primary|home/"_s + QLatin1String(APPLICATION_NAME));
        QVERIFY(root.mkpath(profile));
        QVERIFY(QFile::link(profile, root.filePath(u"alias"_s)));
        setupEnvironment(temporaryDir);
        const auto executable = QString::fromLatin1(APPLICATION_EXECUTABLE);
        auto primary = OCC::LinuxSingleApplication(executable, executable, OCC::SocketApi::runtimeSocketPath(), profile);
        QVERIFY(primary.isPrimaryInstance());
        auto messages = QSignalSpy(&primary, &OCC::LinuxSingleApplication::messageReceived);

        auto environment = QProcessEnvironment::systemEnvironment();
        environment.insert(u"XDG_RUNTIME_DIR"_s, root.filePath(u"other-runtime"_s));
        environment.insert(u"XDG_STATE_HOME"_s, root.filePath(u"other-state"_s));
        environment.insert(u"XDG_CONFIG_HOME"_s, root.filePath(u"other-home"_s));
        environment.insert(u"XDG_DATA_HOME"_s, root.filePath(u"data"_s));
        auto secondary = QProcess();
        secondary.setWorkingDirectory(root.path());
        secondary.setProcessEnvironment(environment);
        secondary.start(QLatin1String(NEXTCLOUD_EXECUTABLE_PATH), options);
        if (matches) {
            // A busy primary should not need to process events before the sender can exit.
            QVERIFY2(secondary.waitForFinished(processTimeoutMs), qPrintable(secondary.errorString()));
            QCOMPARE(secondary.exitCode(), 0);
            QTRY_COMPARE(messages.size(), 1);
            const auto message = messages.first().first().toByteArray();
            QVERIFY(message.endsWith("|--quit"));
            QVERIFY(!message.contains("--confdir"));
            QVERIFY(!message.contains("primary|home"));
        } else {
            QTRY_COMPARE(secondary.state(), QProcess::NotRunning);
            QVERIFY(secondary.exitCode() != 0);
            QVERIFY(messages.isEmpty());
        }
        QCOMPARE(secondary.exitStatus(), QProcess::NormalExit);
    }
};

QTEST_APPLESS_MAIN(TestApplicationOptions)
#include "testapplicationoptions.moc"
