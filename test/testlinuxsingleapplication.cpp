/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QDeadlineTimer>
#include <QFile>
#include <QLocalServer>
#include <QProcess>
#include <QProcessEnvironment>
#include <QSocketNotifier>
#include <QTextStream>
#include <QTimer>
#include <QtTest>

#include <cstdio>
#include <memory>
#include <utility>
#include <vector>

#include "gui/linuxsingleapplication.h"
#include <kdsingleapplication_version.h>

using namespace Qt::StringLiterals;

static constexpr auto forwardingFailed = 2;

class TestLinuxSingleApplication : public QObject
{
    Q_OBJECT

    static constexpr auto processTimeoutMs = 5000;

    std::unique_ptr<QTemporaryDir> _directory;
    QProcessEnvironment _environment;
    std::vector<std::unique_ptr<QProcess>> _processes;

    QProcess *startChild(const QString &name, const QString &session, const QString &message = {}, bool legacy = false)
    {
        auto environment = _environment;
        if (session.isNull()) {
            environment.remove(u"XDG_SESSION_ID"_s);
        } else {
            environment.insert(u"XDG_SESSION_ID"_s, session);
        }
        auto process = std::make_unique<QProcess>();
        process->setProcessEnvironment(environment);
        const auto mode = legacy ? u"--legacy"_s : u"--child"_s;
        process->start(QCoreApplication::applicationFilePath(), {mode, name, message});
        _processes.push_back(std::move(process));
        return _processes.back().get();
    }

    [[nodiscard]] QByteArray readLine(QProcess *process) const
    {
        auto deadline = QDeadlineTimer(processTimeoutMs);
        while (!process->canReadLine() && !deadline.hasExpired()) {
            if (!process->waitForReadyRead(deadline.remainingTime())) {
                break;
            }
        }
        return process->readLine().trimmed();
    }

    void stopChild(QProcess *process) const
    {
        process->write("quit\n");
        QVERIFY(process->waitForFinished(processTimeoutMs));
        QCOMPARE(process->exitStatus(), QProcess::NormalExit);
        QCOMPARE(process->exitCode(), 0);
    }

private Q_SLOTS:
    void init()
    {
        _directory = std::make_unique<QTemporaryDir>(QDir::tempPath() + u"/nc-si-XXXXXX"_s);
        QVERIFY(_directory->isValid());
        _environment = QProcessEnvironment::systemEnvironment();
        _environment.insert(u"TMPDIR"_s, _directory->path());
        _environment.insert(u"XDG_STATE_HOME"_s, _directory->path());
        _environment.insert(u"XDG_RUNTIME_DIR"_s, _directory->path());
    }

    void cleanup()
    {
        for (const auto &process : _processes) {
            if (process->state() != QProcess::NotRunning) {
                process->write("quit\n");
                if (!process->waitForFinished(processTimeoutMs)) {
                    process->kill();
                    process->waitForFinished(processTimeoutMs);
                }
            }
        }
        _processes.clear();
        _directory.reset();
    }

    void sharedAcrossSessions_data()
    {
        QTest::addColumn<QString>("firstSession");
        QTest::addColumn<QString>("secondSession");
        QTest::addColumn<QStringList>("changedDirectories");
        const auto runtime = u"XDG_RUNTIME_DIR"_s;
        const auto state = u"XDG_STATE_HOME"_s;
        QTest::newRow("unset-to-set") << QString() << u"session-1"_s << QStringList{};
        QTest::newRow("set-to-unset") << u"session-1"_s << QString() << QStringList{};
        QTest::newRow("different-sessions") << u"session-1"_s << u"session-2"_s << QStringList{};
        QTest::newRow("same-session") << u"session-1"_s << u"session-1"_s << QStringList{};
        QTest::newRow("different-runtime-and-session") << u"session-1"_s << u"session-2"_s << QStringList{runtime};
        QTest::newRow("different-runtime-same-session") << u"session-1"_s << u"session-1"_s << QStringList{runtime};
        QTest::newRow("different-state-and-session") << u"session-1"_s << u"session-2"_s << QStringList{state};
        QTest::newRow("different-state-same-session") << u"session-1"_s << u"session-1"_s << QStringList{state};
        QTest::newRow("different-runtime-state-and-session") << u"session-1"_s << u"session-2"_s << QStringList{runtime, state};
    }

    void sharedAcrossSessions()
    {
        QFETCH(QString, firstSession);
        QFETCH(QString, secondSession);
        QFETCH(QStringList, changedDirectories);
        const auto identity = u"nextcloud-session-test"_s;
        auto primary = startChild(identity, firstSession);
        QCOMPARE(readLine(primary), QByteArray("PRIMARY"));
        for (const auto &variable : std::as_const(changedDirectories)) {
            const auto directory = _directory->filePath(variable);
            QVERIFY(QDir().mkdir(directory));
            _environment.insert(variable, directory);
        }
        const auto message = u"forwarded action"_s;
        auto secondary = startChild(identity, secondSession, message);
        QCOMPARE(readLine(secondary), QByteArray("SECONDARY"));
        QVERIFY(secondary->state() == QProcess::NotRunning || secondary->waitForFinished(processTimeoutMs));
        QCOMPARE(secondary->exitStatus(), QProcess::NormalExit);
        constexpr auto supportsCrossSessionForwarding = KDSINGLEAPPLICATION_VERSION >= QT_VERSION_CHECK(1, 1, 0);
        if (firstSession == secondSession || supportsCrossSessionForwarding) {
            QCOMPARE(secondary->exitCode(), 0);
            QCOMPARE(readLine(primary), QByteArray("MESSAGE ") + message.toUtf8().toHex());
        } else {
            QCOMPARE(secondary->exitCode(), forwardingFailed);
            const auto localMessage = u"local action"_s;
            auto local = startChild(identity, firstSession, localMessage);
            QCOMPARE(readLine(local), QByteArray("SECONDARY"));
            QCOMPARE(readLine(primary), QByteArray("MESSAGE ") + localMessage.toUtf8().toHex());
        }
        QCOMPARE(primary->state(), QProcess::Running);
    }

    void temporaryFileCleanupAcrossSessions()
    {
        const auto identity = QDir(_directory->path()).dirName();
        auto primary = startChild(identity, u"session-1"_s);
        QCOMPARE(readLine(primary), QByteArray("PRIMARY"));

        QVERIFY(_directory->remove());
        const auto other = QTemporaryDir(QDir::tempPath() + u"/nc-si-XXXXXX"_s);
        QVERIFY(other.isValid());
        for (const auto &variable : {u"HOME"_s, u"TMPDIR"_s, u"XDG_RUNTIME_DIR"_s, u"XDG_STATE_HOME"_s}) {
            _environment.insert(variable, other.path());
        }
        auto secondary = startChild(identity, u"session-2"_s);
        QCOMPARE(readLine(secondary), QByteArray("SECONDARY"));
        QVERIFY(secondary->state() == QProcess::NotRunning || secondary->waitForFinished(processTimeoutMs));
        QCOMPARE(secondary->exitCode(), 0);
        QCOMPARE(primary->state(), QProcess::Running);

        primary->kill();
        QVERIFY(primary->waitForFinished(processTimeoutMs));
        auto replacement = startChild(identity, u"session-2"_s);
        auto contender = startChild(identity, u"session-3"_s);
        const auto roles = QList{readLine(replacement), readLine(contender)};
        QCOMPARE(roles.count("PRIMARY"), 1);
        QCOMPARE(roles.count("SECONDARY"), 1);
    }

    void upgrade_data()
    {
        QTest::addColumn<bool>("legacyFirst");
        QTest::newRow("old-then-new") << true;
        QTest::newRow("new-then-old") << false;
    }

    void upgrade()
    {
        QFETCH(bool, legacyFirst);
        const auto identity = u"nextcloud-upgrade"_s;
        const auto session = u"session-1"_s;
        auto primary = startChild(identity, session, {}, legacyFirst);
        QCOMPARE(readLine(primary), QByteArray("PRIMARY"));
        const auto message = u"MSG_SHOWMAINDIALOG"_s;
        auto secondary = startChild(identity, session, message, !legacyFirst);
        QCOMPARE(readLine(secondary), QByteArray("SECONDARY"));
        QCOMPARE(readLine(primary), QByteArray("MESSAGE ") + message.toUtf8().toHex());
        stopChild(primary);
        QCOMPARE(readLine(startChild(identity, session)), QByteArray("PRIMARY"));
    }

    void runningClientWithDifferentGuard()
    {
        const auto identity = u"nextcloud-upgrade"_s;
        auto shell = QLocalServer();
        QVERIFY(shell.listen(_directory->filePath(u"socket"_s)));
        auto secondary = startChild(identity, {});
        QCOMPARE(readLine(secondary), QByteArray("SECONDARY"));
        QVERIFY(secondary->state() == QProcess::NotRunning || secondary->waitForFinished(processTimeoutMs));
        shell.close();
        QCOMPARE(readLine(startChild(identity, {})), QByteArray("PRIMARY"));
    }

    void doNotSendProfileCommandsToLegacyClient()
    {
        const auto identity = u"nextcloud-upgrade"_s;
        const auto session = u"session-1"_s;
        auto primary = startChild(identity, session, {}, true);
        QCOMPARE(readLine(primary), QByteArray("PRIMARY"));
        auto secondary = startChild(identity, session, u"MSG_PARSEOPTIONS:nextcloud|--pause"_s);
        QVERIFY(secondary->waitForFinished(processTimeoutMs));
        QCOMPARE(secondary->exitStatus(), QProcess::NormalExit);
        QCOMPARE(secondary->exitCode(), forwardingFailed);
        QCOMPARE(primary->state(), QProcess::Running);
    }

    void takeoverAfterExit()
    {
        const auto identity = u"nextcloud-takeover-test"_s;
        auto first = startChild(identity, u"session-1"_s);
        QCOMPARE(readLine(first), QByteArray("PRIMARY"));
        stopChild(first);
        auto replacement = startChild(identity, u"session-2"_s);
        QCOMPARE(readLine(replacement), QByteArray("PRIMARY"));
        stopChild(replacement);
    }

    void distinctIdentities()
    {
        auto first = startChild(u"nextcloud-first-brand"_s, u"session-1"_s);
        auto second = startChild(u"nextcloud-second-brand"_s, u"session-1"_s);
        QCOMPARE(readLine(first), QByteArray("PRIMARY"));
        QCOMPARE(readLine(second), QByteArray("PRIMARY"));
        QCOMPARE(first->state(), QProcess::Running);
        QCOMPARE(second->state(), QProcess::Running);
    }
};

template<typename Guard>
static int runChild(QCoreApplication &application, Guard &guard, const QString &message)
{
    constexpr auto childLifetimeMs = 15000;
    auto output = QTextStream(stdout);
    if (!guard.isPrimaryInstance()) {
        output << u"SECONDARY\n"_s << Qt::flush;
        if (!message.isEmpty() && !guard.sendMessage(message.toUtf8())) {
            return forwardingFailed;
        }
        return 0;
    }
    QObject::connect(&guard, &Guard::messageReceived, &application, [&](const auto &message) {
        output << u"MESSAGE "_s << QString::fromLatin1(message.toHex()) << Qt::endl;
    });
    auto input = QFile();
    if (!input.open(stdin, QIODevice::ReadOnly)) {
        return 2;
    }
    auto notifier = QSocketNotifier(fileno(stdin), QSocketNotifier::Read);
    QObject::connect(&notifier, &QSocketNotifier::activated, &application, [&] {
        if (input.readLine().trimmed() == "quit") {
            application.quit();
        }
    });
    QTimer::singleShot(childLifetimeMs, &application, [&] {
        application.exit(3);
    });
    output << u"PRIMARY\n"_s << Qt::flush;
    return application.exec();
}

int main(int argc, char **argv)
{
    auto application = QCoreApplication(argc, argv);
    const auto arguments = application.arguments();
    if (arguments.size() == 4 && (arguments.at(1) == u"--child" || arguments.at(1) == u"--legacy")) {
        const auto &name = arguments.at(2);
        if (arguments.at(1) == u"--legacy") {
            auto guard = KDSingleApplication(name);
            return runChild(application, guard, arguments.at(3));
        }
        const auto runtime = QDir(qEnvironmentVariable("XDG_RUNTIME_DIR"));
        auto guard = OCC::LinuxSingleApplication(name, name, runtime.filePath(u"socket"_s), QDir::tempPath());
        return runChild(application, guard, arguments.at(3));
    }

    auto test = TestLinuxSingleApplication();
    return QTest::qExec(&test, argc, argv);
}

#include "testlinuxsingleapplication.moc"
