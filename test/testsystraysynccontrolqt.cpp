/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>

#include <QAction>
#include <QByteArray>
#include <QColor>
#include <QIcon>
#include <QImage>
#include <QMenu>
#include <QPalette>
#include <QSize>
#include <QStyle>

#include "systray.h"

#include "systraysynccontroltesthelper.h"

using namespace OCC;
using namespace Qt::StringLiterals;

class TestSystraySyncControlQt : public QObject
{
    Q_OBJECT

    SystraySyncControlTestHelper _helper;

    static QAction *pauseSyncAction(QMenu &menu, Systray *systray)
    {
        setupQtTrayContextMenu(&menu, systray);
        return menu.findChild<QAction *>(QStringLiteral("trayPauseSyncAction"));
    }

    static QAction *resumeSyncAction(const QMenu &menu)
    {
        return menu.findChild<QAction *>(QStringLiteral("trayResumeSyncAction"));
    }

    static QPalette opaqueMenuPalette()
    {
        auto palette = QPalette{};
        palette.setColor(QPalette::Text, Qt::black);
        palette.setColor(QPalette::WindowText, Qt::black);
        return palette;
    }

    static QSize expectedMenuIconSize(const QMenu &menu)
    {
        static constexpr auto fallbackIconSize = 16;
        auto iconSize = fallbackIconSize;
        if (menu.style()) {
            const auto styleIconSize = menu.style()->pixelMetric(QStyle::PM_SmallIconSize, nullptr, &menu);
            if (styleIconSize > 0) {
                iconSize = styleIconSize;
            }
        }
        return QSize(iconSize, iconSize);
    }

    static QImage renderIconImage(const QIcon &icon, const QSize &iconSize)
    {
        static constexpr auto devicePixelRatio = 1.0;
        return icon.pixmap(iconSize, devicePixelRatio, QIcon::Normal, QIcon::Off).toImage().convertToFormat(QImage::Format_ARGB32);
    }

    static QByteArray iconAlphaMask(const QImage &image)
    {
        auto alphaMask = QByteArray{};
        alphaMask.reserve(image.width() * image.height());
        for (auto y = 0; y < image.height(); ++y) {
            for (auto x = 0; x < image.width(); ++x) {
                alphaMask.append(static_cast<char>(image.pixelColor(x, y).alpha()));
            }
        }
        return alphaMask;
    }

    static void verifyIconShape(const QAction *action, const QString &expectedIconPath, const QMenu &menu)
    {
        QVERIFY(action);
        QVERIFY(!action->icon().isNull());

        const auto expectedIcon = QIcon{expectedIconPath};
        QVERIFY(!expectedIcon.isNull());

        const auto iconSize = expectedMenuIconSize(menu);
        const auto actualImage = renderIconImage(action->icon(), iconSize);
        const auto expectedImage = renderIconImage(expectedIcon, iconSize);
        QCOMPARE(actualImage.size(), expectedImage.size());

        const auto actualMask = iconAlphaMask(actualImage);
        const auto expectedMask = iconAlphaMask(expectedImage);
        QVERIFY(actualMask.count('\0') < actualMask.size());
        QCOMPARE(actualMask, expectedMask);
    }

private Q_SLOTS:
    void initTestCase()
    {
        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        QVERIFY(_helper.initialize());
    }

    void cleanupTestCase()
    {
        _helper.cleanup();
    }

    void menuIconsUseTheMenuPalette()
    {
        const auto iconColor = QColor{QStringLiteral("#f1e2d3")};
        auto darkPalette = QPalette{};
        darkPalette.setColor(QPalette::Base, Qt::black);
        darkPalette.setColor(QPalette::Window, Qt::black);
        darkPalette.setColor(QPalette::Text, iconColor);

        auto menu = QMenu{};
        menu.setPalette(darkPalette);
        QCOMPARE(nativeMenuIconPalette(&menu).color(QPalette::Active, QPalette::Text), iconColor);
    }

    void defaultWindowRequestsSettings()
    {
        const auto systray = Systray::instance();
        const auto settingsRequest = QSignalSpy(systray, &Systray::openSettings);

        systray->showWindow();

        QCOMPARE_EQ(settingsRequest.count(), 1);
    }

    void globalActionIsHiddenWithoutClassicFoldersAndTogglesAllFolders()
    {
        const auto systray = Systray::instance();

        // An account without classic folders is also the state used by a File Provider-only client.
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Unavailable);

        auto unavailableMenu = QMenu{};
        QVERIFY(!pauseSyncAction(unavailableMenu, systray));
        QVERIFY(!resumeSyncAction(unavailableMenu));

        QVERIFY(_helper.addClassicFolders());
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Pause);

        auto pauseMenu = QMenu{};
        const auto pauseAction = pauseSyncAction(pauseMenu, systray);
        QVERIFY(pauseAction);
        QVERIFY(!resumeSyncAction(pauseMenu));
        QCOMPARE(pauseAction->text(), Systray::tr("Pause sync for all"));
        pauseAction->trigger();

        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(_helper.secondFolder()->syncPaused());
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Resume);

        auto resumeMenu = QMenu{};
        QVERIFY(!pauseSyncAction(resumeMenu, systray));
        const auto resumeAction = resumeSyncAction(resumeMenu);
        QVERIFY(resumeAction);
        QCOMPARE(resumeAction->text(), Systray::tr("Resume sync for all"));
        resumeAction->trigger();

        QVERIFY(!_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Pause);
    }

    void syncControlActionsUseActionGlyphs()
    {
        const auto systray = Systray::instance();
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Pause);

        auto pauseMenu = QMenu{};
        pauseMenu.setPalette(opaqueMenuPalette());
        const auto pauseAction = pauseSyncAction(pauseMenu, systray);
        QVERIFY(pauseAction);
        verifyIconShape(pauseAction, ":/client/theme/pause.svg"_L1, pauseMenu);
        pauseAction->trigger();

        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Resume);
        auto resumeMenu = QMenu{};
        resumeMenu.setPalette(opaqueMenuPalette());
        setupQtTrayContextMenu(&resumeMenu, systray);
        QVERIFY(!resumeMenu.findChild<QAction *>(QStringLiteral("trayPauseSyncAction")));
        const auto actualResumeAction = resumeSyncAction(resumeMenu);
        QVERIFY(actualResumeAction);
        verifyIconShape(actualResumeAction, ":/client/theme/play.svg"_L1, resumeMenu);
        actualResumeAction->trigger();

        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Pause);
    }

    void partiallyPausedFoldersOfferPauseAndResume()
    {
        const auto systray = Systray::instance();

        _helper.firstFolder()->setSyncPaused(true);
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::PauseAndResume);

        auto resumeMenu = QMenu{};
        const auto pauseAction = pauseSyncAction(resumeMenu, systray);
        const auto resumeAction = resumeSyncAction(resumeMenu);
        QVERIFY(pauseAction);
        QVERIFY(resumeAction);
        QCOMPARE(pauseAction->text(), Systray::tr("Pause sync for all"));
        QCOMPARE(resumeAction->text(), Systray::tr("Resume sync for all"));
        resumeAction->trigger();

        QVERIFY(!_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Pause);

        _helper.firstFolder()->setSyncPaused(true);
        auto pauseMenu = QMenu{};
        const auto mixedPauseAction = pauseSyncAction(pauseMenu, systray);
        QVERIFY(mixedPauseAction);
        QVERIFY(resumeSyncAction(pauseMenu));
        mixedPauseAction->trigger();

        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(_helper.secondFolder()->syncPaused());
        QVERIFY(systray->syncControlState() == Systray::SyncControlState::Resume);
    }

    void initialFolderStatesShowWaitingToStart()
    {
        const auto firstFolder = _helper.firstFolder();
        const auto secondFolder = _helper.secondFolder();
        QVERIFY(firstFolder);
        QVERIFY(secondFolder);

        firstFolder->setSyncPaused(false);
        secondFolder->setSyncPaused(false);
        firstFolder->setSyncState(SyncResult::Undefined);
        secondFolder->setSyncState(SyncResult::NotYetStarted);

        auto overallStatus = SyncResult::Success;
        auto hasUnresolvedConflicts = true;
        auto *overallProgressInfo = static_cast<ProgressInfo *>(nullptr);
        FolderMan::trayOverallStatus({firstFolder, secondFolder}, &overallStatus, &hasUnresolvedConflicts, &overallProgressInfo);

        QCOMPARE(overallStatus, SyncResult::NotYetStarted);
        QCOMPARE(FolderMan::trayTooltipStatusString(overallStatus, hasUnresolvedConflicts, false, overallProgressInfo),
                 QStringLiteral("Waiting to start syncing."));
    }
};

QTEST_MAIN(TestSystraySyncControlQt)
#include "testsystraysynccontrolqt.moc"
