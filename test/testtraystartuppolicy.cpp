/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "tray/traystartuppolicy.h"

#include <QtTest>

#include <utility>

using namespace OCC;
using namespace Qt::StringLiterals;

using StartupAction = TrayStartupPolicy::StartupAction;
using RetryAction = TrayStartupPolicy::RetryAction;

namespace
{

constexpr auto neverAvailable = 0;

/** Runs background checks until one stops retrying; returns that action and the number of its check. */
std::pair<RetryAction, int> runBackgroundRetries(const int trayAvailableFromRetry)
{
    const auto retryLimit = TrayStartupPolicy::maxBackgroundRetries * 2;
    for (auto retry = 1; retry <= retryLimit; ++retry) {
        const auto trayAvailable = trayAvailableFromRetry != neverAvailable && retry >= trayAvailableFromRetry;
        const auto action = TrayStartupPolicy::backgroundRetryAction(trayAvailable, retry);
        if (action != RetryAction::RetryLater) {
            return {action, retry};
        }
    }
    return {RetryAction::RetryLater, retryLimit};
}

}

class TestTrayStartupPolicy : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testIsDesktopSession_data()
    {
        QTest::addColumn<QString>("desktopSession");
        QTest::addColumn<QString>("desktopName");
        QTest::addColumn<bool>("expected");

        QTest::newRow("ubuntu:GNOME contains ubuntu") << u"ubuntu:GNOME"_s << u"ubuntu"_s << true;
        QTest::newRow("ubuntu:GNOME contains gnome") << u"ubuntu:GNOME"_s << u"gnome"_s << true;
        QTest::newRow("plain ubuntu") << u"ubuntu"_s << u"ubuntu"_s << true;
        QTest::newRow("upper-case Ubuntu") << u"Ubuntu"_s << u"ubuntu"_s << true;
        QTest::newRow("XFCE") << u"XFCE"_s << u"xfce"_s << true;
        QTest::newRow("empty entries are skipped") << u"::ubuntu:"_s << u"ubuntu"_s << true;
        QTest::newRow("GNOME is not ubuntu") << u"GNOME"_s << u"ubuntu"_s << false;
        QTest::newRow("KDE is not ubuntu") << u"KDE"_s << u"ubuntu"_s << false;
        QTest::newRow("empty session") << QString{} << u"ubuntu"_s << false;
        QTest::newRow("only separators") << u":"_s << u"ubuntu"_s << false;
        QTest::newRow("entries must match completely") << u"ubuntu-wayland:GNOME"_s << u"ubuntu"_s << false;
    }

    void testIsDesktopSession()
    {
        QFETCH(QString, desktopSession);
        QFETCH(QString, desktopName);
        QFETCH(bool, expected);

        QCOMPARE(TrayStartupPolicy::isDesktopSession(desktopSession, desktopName), expected);
    }

    void testStartupAction_data()
    {
        QTest::addColumn<bool>("trayAvailable");
        QTest::addColumn<bool>("backgroundMode");
        QTest::addColumn<bool>("hasAccounts");
        QTest::addColumn<QString>("desktopSession");
        QTest::addColumn<StartupAction>("expected");

        QTest::newRow("tray available, interactive") << true << false << true << u"KDE"_s << StartupAction::ShowTray;
        QTest::newRow("tray available, background") << true << true << true << u"KDE"_s << StartupAction::ShowTray;
        QTest::newRow("tray available, no accounts") << true << true << false << u"KDE"_s << StartupAction::ShowTray;

        QTest::newRow("no accounts, interactive") << false << false << false << u"KDE"_s << StartupAction::None;
        QTest::newRow("no accounts, background") << false << true << false << u"KDE"_s << StartupAction::None;

        QTest::newRow("interactive, ubuntu:GNOME") << false << false << true << u"ubuntu:GNOME"_s << StartupAction::RetryInBackground;
        QTest::newRow("interactive, ubuntu") << false << false << true << u"ubuntu"_s << StartupAction::RetryInBackground;
        QTest::newRow("interactive, GNOME") << false << false << true << u"GNOME"_s << StartupAction::ShowMainDialogAndRetryOnce;
        QTest::newRow("interactive, KDE") << false << false << true << u"KDE"_s << StartupAction::ShowMainDialogAndRetryOnce;
        QTest::newRow("interactive, empty session") << false << false << true << QString{} << StartupAction::ShowMainDialogAndRetryOnce;

        QTest::newRow("background, ubuntu:GNOME") << false << true << true << u"ubuntu:GNOME"_s << StartupAction::RetryInBackground;
        QTest::newRow("background, GNOME") << false << true << true << u"GNOME"_s << StartupAction::RetryInBackground;
        QTest::newRow("background, KDE") << false << true << true << u"KDE"_s << StartupAction::RetryInBackground;
        QTest::newRow("background, empty session") << false << true << true << QString{} << StartupAction::RetryInBackground;
    }

    void testStartupAction()
    {
        QFETCH(bool, trayAvailable);
        QFETCH(bool, backgroundMode);
        QFETCH(bool, hasAccounts);
        QFETCH(QString, desktopSession);
        QFETCH(StartupAction, expected);

        QCOMPARE(TrayStartupPolicy::startupAction(trayAvailable, backgroundMode, hasAccounts, desktopSession), expected);
    }

    void testBackgroundRetryShowsTrayWhenItAppears_data()
    {
        QTest::addColumn<int>("trayAvailableFromRetry");

        QTest::newRow("first retry") << 1;
        QTest::newRow("middle retry") << TrayStartupPolicy::maxBackgroundRetries / 2;
        QTest::newRow("retry before the last") << TrayStartupPolicy::maxBackgroundRetries - 1;
        QTest::newRow("last retry") << TrayStartupPolicy::maxBackgroundRetries;
    }

    void testBackgroundRetryShowsTrayWhenItAppears()
    {
        QFETCH(int, trayAvailableFromRetry);

        const auto [action, retry] = runBackgroundRetries(trayAvailableFromRetry);
        QCOMPARE(action, RetryAction::ShowTray);
        QCOMPARE(retry, trayAvailableFromRetry);
    }

    void testBackgroundRetryShowsMainDialogWhenBoundIsReached()
    {
        const auto [action, retry] = runBackgroundRetries(neverAvailable);
        QCOMPARE(action, RetryAction::ShowMainDialog);
        QCOMPARE(retry, TrayStartupPolicy::maxBackgroundRetries);
    }

    void testBackgroundRetryAfterBoundStillPrefersTray()
    {
        QCOMPARE(TrayStartupPolicy::backgroundRetryAction(true, TrayStartupPolicy::maxBackgroundRetries + 1), RetryAction::ShowTray);
        QCOMPARE(TrayStartupPolicy::backgroundRetryAction(false, TrayStartupPolicy::maxBackgroundRetries + 1), RetryAction::ShowMainDialog);
    }
};

QTEST_GUILESS_MAIN(TestTrayStartupPolicy)
#include "testtraystartuppolicy.moc"
