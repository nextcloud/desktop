/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>

#include "configfile.h"
#include "folder.h"
#include "macOS/syncintents.h"
#include "macOS/syncintentsbridge.h"

#include "systraysynccontroltesthelper.h"

using namespace OCC;
using namespace Qt::StringLiterals;

class TestSyncIntents : public QObject
{
    Q_OBJECT

    SystraySyncControlTestHelper _helper;

    [[nodiscard]] QList<Folder *> folders() const
    {
        return {_helper.firstFolder(), _helper.secondFolder()};
    }

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(_helper.initialize());
    }

    void cleanupTestCase()
    {
        _helper.cleanup();
    }

    void init()
    {
        ConfigFile().setFoldersPausedByFocus({});
        for (const auto folder : folders()) {
            if (folder) {
                folder->setSyncPaused(false);
            }
        }
    }

    // Runs first, before testPauseAndResumeAllFolders adds the folders.
    void testWithoutSyncFolders()
    {
        QString errorMessage;
        QVERIFY(!Mac::SyncIntents::setSyncPaused(true, &errorMessage));
        QCOMPARE(errorMessage, u"There are no sync folders to pause."_s);
        QVERIFY(!Mac::SyncIntents::setSyncPaused(false, &errorMessage));
        QCOMPARE(errorMessage, u"There are no sync folders to resume."_s);
        QVERIFY(!Mac::SyncIntents::setSyncPaused(true, nullptr));

        QCOMPARE(Mac::SyncIntents::syncStatus(), u"There are no sync folders configured."_s);

        Mac::SyncIntents::setFocusPausesSync(true);
        QVERIFY(ConfigFile().foldersPausedByFocus().isEmpty());

        NSError *error = nil;
        QVERIFY(![NCSyncIntentsBridge setSyncPaused:YES error:&error]);
        QVERIFY(error);
        QCOMPARE(QString::fromNSString(error.localizedDescription), u"There are no sync folders to pause."_s);
        QCOMPARE(QString::fromNSString([NCSyncIntentsBridge syncStatus]), u"There are no sync folders configured."_s);
    }

    void testPauseAndResumeAllFolders()
    {
        QVERIFY(_helper.addClassicFolders());
        QCOMPARE(Mac::SyncIntents::syncStatus(), u"Waiting to start syncing."_s);

        QString errorMessage;
        QVERIFY(Mac::SyncIntents::setSyncPaused(true, &errorMessage));
        QVERIFY(errorMessage.isEmpty());
        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(_helper.secondFolder()->syncPaused());
        QCOMPARE(Mac::SyncIntents::syncStatus(), u"Sync is paused."_s);

        NSError *error = nil;
        QVERIFY([NCSyncIntentsBridge setSyncPaused:NO error:&error]);
        QVERIFY(!error);
        QVERIFY(!_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
        QCOMPARE(QString::fromNSString([NCSyncIntentsBridge syncStatus]), u"Waiting to start syncing."_s);
    }

    void testFocusResumesOnlyTheFoldersItPaused()
    {
        _helper.firstFolder()->setSyncPaused(true);

        Mac::SyncIntents::setFocusPausesSync(true);
        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(_helper.secondFolder()->syncPaused());
        QCOMPARE(ConfigFile().foldersPausedByFocus(), QStringList{_helper.secondFolder()->alias()});

        // The system applies a filter again when the settings of an active Focus change.
        [NCSyncIntentsBridge setFocusPausesSync:YES];
        QCOMPARE(ConfigFile().foldersPausedByFocus(), QStringList{_helper.secondFolder()->alias()});

        [NCSyncIntentsBridge setFocusPausesSync:NO];
        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
        QVERIFY(ConfigFile().foldersPausedByFocus().isEmpty());
    }

    void testExplicitCommandReplacesFocus()
    {
        Mac::SyncIntents::setFocusPausesSync(true);
        QCOMPARE(ConfigFile().foldersPausedByFocus().size(), folders().size());

        QVERIFY(Mac::SyncIntents::setSyncPaused(false, nullptr));
        QVERIFY(ConfigFile().foldersPausedByFocus().isEmpty());

        _helper.firstFolder()->setSyncPaused(true);
        Mac::SyncIntents::setFocusPausesSync(false);
        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
    }

    void testFocusEndWithoutStartKeepsPausedFolders()
    {
        _helper.firstFolder()->setSyncPaused(true);

        Mac::SyncIntents::setFocusPausesSync(false);
        QVERIFY(_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
    }

    void testFocusEndAfterRestartResumesRememberedFolders()
    {
        // A Focus that started before a restart, and a folder removed meanwhile.
        _helper.secondFolder()->setSyncPaused(true);
        ConfigFile().setFoldersPausedByFocus({_helper.secondFolder()->alias(), u"removed"_s});

        Mac::SyncIntents::setFocusPausesSync(false);
        QVERIFY(!_helper.firstFolder()->syncPaused());
        QVERIFY(!_helper.secondFolder()->syncPaused());
        QVERIFY(ConfigFile().foldersPausedByFocus().isEmpty());
    }
};

QTEST_MAIN(TestSyncIntents)
#include "testsyncintents.moc"
