/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "application.h"

#include <QtTest>

#include <optional>

using namespace Qt::StringLiterals;
using namespace OCC;

class TestApplication : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testRequestedSyncPausedForOption_data()
    {
        QTest::addColumn<QString>("option");
        QTest::addColumn<std::optional<bool>>("expected");

        QTest::newRow("pause") << u"--pause"_s << std::optional<bool>{true};
        QTest::newRow("resume") << u"--resume"_s << std::optional<bool>{false};
        QTest::newRow("unrelated option") << u"--quit"_s << std::optional<bool>{};
        QTest::newRow("empty") << QString{} << std::optional<bool>{};
        QTest::newRow("single dash") << u"-pause"_s << std::optional<bool>{};
        QTest::newRow("case differs") << u"--Pause"_s << std::optional<bool>{};
        QTest::newRow("longer option") << u"--paused"_s << std::optional<bool>{};
        QTest::newRow("value attached") << u"--resume=1"_s << std::optional<bool>{};
    }

    void testRequestedSyncPausedForOption()
    {
        QFETCH(QString, option);
        QFETCH(std::optional<bool>, expected);

        QCOMPARE(Application::requestedSyncPausedForOption(option), expected);
    }
};

QTEST_GUILESS_MAIN(TestApplication)
#include "testapplication.moc"
