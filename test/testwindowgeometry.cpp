/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "guiutility.h"
#include "logbrowser.h"

#include <QApplication>
#include <QScreen>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QWindow>

using namespace OCC;

namespace
{

QRect availableArea()
{
    return QGuiApplication::primaryScreen()->availableGeometry();
}

/** Returns a rectangle well inside the primary screen's available area. */
QRect onScreenGeometry()
{
    const auto area = availableArea();
    return {area.topLeft() + QPoint(area.width() / 8, area.height() / 8), QSize(area.width() / 2, area.height() / 2)};
}

}

class TestWindowGeometry : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
    }

    void init()
    {
        QFile::remove(ConfigFile().configFile());
    }

    void windowGeometryRoundTrip()
    {
        const auto savedGeometry = onScreenGeometry();
        QWindow savedWindow;
        savedWindow.setObjectName(QStringLiteral("RoundTripWindow"));
        savedWindow.setGeometry(savedGeometry);
        ConfigFile().saveGeometry(&savedWindow);

        QWindow restoredWindow;
        restoredWindow.setObjectName(QStringLiteral("RoundTripWindow"));
        ConfigFile().restoreGeometry(&restoredWindow);

        QCOMPARE(restoredWindow.geometry(), savedGeometry);
    }

    void restoreWithoutSavedGeometryKeepsTheDefault()
    {
        const auto defaultGeometry = onScreenGeometry();
        QWindow window;
        window.setObjectName(QStringLiteral("NeverSavedWindow"));
        window.setGeometry(defaultGeometry);

        ConfigFile().restoreGeometry(&window);

        QCOMPARE(window.geometry(), defaultGeometry);
    }

    void restoreKeepsOnlyTheSizeOfAnOffScreenPosition()
    {
        const auto defaultGeometry = onScreenGeometry();
        const auto offScreenTopLeft = QPoint(availableArea().right() + availableArea().width(), availableArea().bottom());
        QWindow savedWindow;
        savedWindow.setObjectName(QStringLiteral("DisconnectedScreenWindow"));
        savedWindow.setGeometry(QRect(offScreenTopLeft, defaultGeometry.size() / 2));
        ConfigFile().saveGeometry(&savedWindow);

        QWindow restoredWindow;
        restoredWindow.setObjectName(QStringLiteral("DisconnectedScreenWindow"));
        restoredWindow.setGeometry(defaultGeometry);
        ConfigFile().restoreGeometry(&restoredWindow);

        QCOMPARE(restoredWindow.position(), defaultGeometry.topLeft());
        QCOMPARE(restoredWindow.size(), defaultGeometry.size() / 2);
    }

    void restoreKeepsTheSizeWithinTheWindowLimits()
    {
        const auto savedGeometry = onScreenGeometry();
        QWindow savedWindow;
        savedWindow.setObjectName(QStringLiteral("LimitedWindow"));
        savedWindow.setGeometry(savedGeometry);
        ConfigFile().saveGeometry(&savedWindow);

        const auto minimumSize = savedGeometry.size() + QSize(1, 1);
        QWindow tooSmallWindow;
        tooSmallWindow.setObjectName(QStringLiteral("LimitedWindow"));
        tooSmallWindow.setMinimumSize(minimumSize);
        ConfigFile().restoreGeometry(&tooSmallWindow);
        QCOMPARE(tooSmallWindow.size(), minimumSize);

        const auto maximumSize = savedGeometry.size() - QSize(1, 1);
        QWindow tooLargeWindow;
        tooLargeWindow.setObjectName(QStringLiteral("LimitedWindow"));
        tooLargeWindow.setMaximumSize(maximumSize);
        ConfigFile().restoreGeometry(&tooLargeWindow);
        QCOMPARE(tooLargeWindow.size(), maximumSize);
    }

    void rememberedWindowGeometrySurvivesReopening()
    {
        const auto movedGeometry = onScreenGeometry();
        {
            QWindow firstWindow;
            Utility::rememberWindowGeometry(&firstWindow, QStringLiteral("ShareDialog"));
            QCOMPARE(firstWindow.objectName(), QStringLiteral("ShareDialog"));
            firstWindow.show();
            QVERIFY(QTest::qWaitForWindowExposed(&firstWindow));
            firstWindow.setGeometry(movedGeometry);
            QTRY_COMPARE(firstWindow.geometry(), movedGeometry);
            firstWindow.hide();
        }

        QWindow reopenedWindow;
        Utility::rememberWindowGeometry(&reopenedWindow, QStringLiteral("ShareDialog"));
        QCOMPARE(reopenedWindow.geometry(), movedGeometry);
    }

    void logWindowSavesItsSizeWhenClosedWithEscape()
    {
        const auto area = availableArea();
        const auto resizedSize = QSize(area.width() * 3 / 4, area.height() * 3 / 4);
        {
            LogBrowser logBrowser;
            logBrowser.show();
            QVERIFY(QTest::qWaitForWindowExposed(&logBrowser));
            logBrowser.resize(resizedSize);
            QTRY_COMPARE(logBrowser.size(), resizedSize);

            QTest::keyClick(&logBrowser, Qt::Key_Escape);
            QVERIFY(!logBrowser.isVisible());
        }

        LogBrowser reopenedLogBrowser;
        QCOMPARE(reopenedLogBrowser.size(), resizedSize);
    }
};

QTEST_MAIN(TestWindowGeometry)
#include "testwindowgeometry.moc"
