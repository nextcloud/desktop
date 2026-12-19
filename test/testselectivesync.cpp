/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2018 ownCloud, Inc.
 * SPDX-License-Identifier: CC0-1.0
 * 
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>
#include "syncenginetestutils.h"
#include <syncengine.h>

using namespace OCC;


class TestSelectiveSync : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        Logger::instance()->setLogFlush(true);
        Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testSelectiveSyncBigFolders()
    {
        FakeFolder fakeFolder { FileInfo::A12_B12_C12_S12() };
        SyncOptions options;
        options._newBigFolderSizeLimit = 20000; // 20 K
        fakeFolder.syncEngine().setSyncOptions(options);

        QStringList sizeRequests;
        fakeFolder.setServerOverride([&](QNetworkAccessManager::Operation, const QNetworkRequest &req, QIODevice *device)
                                         -> QNetworkReply * {
            // Record what path we are querying for the size
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toString() == "PROPFIND") {
                if (device->readAll().contains("<size ")) {
                    sizeRequests << req.url().path();
                }
            }
            return nullptr;
        });

        QSignalSpy newBigFolder(&fakeFolder.syncEngine(), &SyncEngine::newBigFolder);

        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        fakeFolder.remoteModifier().createDir("A/newBigDir");
        fakeFolder.remoteModifier().createDir("A/newBigDir/subDir");
        fakeFolder.remoteModifier().insert("A/newBigDir/subDir/bigFile", options._newBigFolderSizeLimit + 10);
        fakeFolder.remoteModifier().insert("A/newBigDir/subDir/smallFile", 10);

        fakeFolder.remoteModifier().createDir("B/newSmallDir");
        fakeFolder.remoteModifier().createDir("B/newSmallDir/subDir");
        fakeFolder.remoteModifier().insert("B/newSmallDir/subDir/smallFile", 10);

        // Because the test system don't do that automatically
        fakeFolder.remoteModifier().find("A/newBigDir")->extraDavProperties = "<oc:size>20020</oc:size>";
        fakeFolder.remoteModifier().find("A/newBigDir/subDir")->extraDavProperties = "<oc:size>20020</oc:size>";
        fakeFolder.remoteModifier().find("B/newSmallDir")->extraDavProperties = "<oc:size>10</oc:size>";
        fakeFolder.remoteModifier().find("B/newSmallDir/subDir")->extraDavProperties = "<oc:size>10</oc:size>";

        QVERIFY(fakeFolder.syncOnce());

        QCOMPARE(newBigFolder.count(), 1);
        QCOMPARE(newBigFolder.first()[0].toString(), QStringLiteral("A/newBigDir"));
        QCOMPARE(newBigFolder.first()[1].toBool(), false);
        newBigFolder.clear();

        QCOMPARE(sizeRequests.count(), 2); // "A/newBigDir" and "B/newSmallDir";
        QCOMPARE(sizeRequests.filter("/subDir").count(), 0); // at no point we should request the size of the subdirs
        sizeRequests.clear();

        auto oldSync = fakeFolder.currentLocalState();
        // syncing again should do the same
        fakeFolder.syncEngine().journal()->schedulePathForRemoteDiscovery(QStringLiteral("A/newBigDir"));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), oldSync);
        QCOMPARE(newBigFolder.count(), 1); // (since we don't have a real Folder, the files were not added to any list)
        newBigFolder.clear();
        QCOMPARE(sizeRequests.count(), 1); // "A/newBigDir";
        sizeRequests.clear();

        // Simulate that we accept all files by setting a wildcard white list
        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncWhiteList,
            QStringList() << QLatin1String("/"));
        fakeFolder.syncEngine().journal()->schedulePathForRemoteDiscovery(QStringLiteral("A/newBigDir"));
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(newBigFolder.count(), 0);
        QCOMPARE(sizeRequests.count(), 0);
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
    }

    void testReenabledFolderDoesNotOverwriteNewerServerFiles()
    {
        // issue #9316: a folder held back by the big folder limit is synced again
        // after its server content changed; old local copies must not replace server files
        FakeFolder fakeFolder{FileInfo{}};
        fakeFolder.remoteModifier().mkdir("parent");
        fakeFolder.remoteModifier().mkdir("parent/big");
        fakeFolder.remoteModifier().mkdir("parent/big/sub");
        fakeFolder.remoteModifier().insert("parent/big/edited.xlsx", 100, 'a');
        fakeFolder.remoteModifier().insert("parent/big/restored.xlsx", 100, 'a');
        fakeFolder.remoteModifier().insert("parent/big/sub/edited.txt", 100, 'a');
        fakeFolder.remoteModifier().insert("parent/big/sub/restored.txt", 100, 'a');
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // Stop syncing the folder, the way the big folder limit does it
        auto journal = fakeFolder.syncEngine().journal();
        journal->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {"parent/big/"});
        // Local edits keep the folders, unchanged files are removed locally
        fakeFolder.localModifier().setContents("parent/big/edited.xlsx", 'L');
        fakeFolder.localModifier().setContents("parent/big/sub/edited.txt", 'L');
        QVERIFY(fakeFolder.syncOnce());
        auto localState = fakeFolder.currentLocalState();
        QVERIFY(localState.find("parent/big/edited.xlsx"));
        QVERIFY(!localState.find("parent/big/restored.xlsx"));
        QVERIFY(!localState.find("parent/big/sub/restored.txt"));

        // Meanwhile the server copies change, and the user puts old copies back locally
        fakeFolder.remoteModifier().setContents("parent/big/edited.xlsx", 'S');
        fakeFolder.remoteModifier().setContents("parent/big/restored.xlsx", 'S');
        fakeFolder.localModifier().insert("parent/big/restored.xlsx", 100, 'a');
        fakeFolder.localModifier().insert("parent/big/sub/restored.txt", 50, 'o');
        QVERIFY(fakeFolder.syncOnce());

        // Sync the folder again, without any further hint to the journal
        journal->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {});
        journal->setSelectiveSyncList(SyncJournalDb::SelectiveSyncWhiteList, {"parent/big/"});

        QStringList uploadedFiles;
        fakeFolder.setServerOverride([&uploadedFiles](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::PutOperation) {
                uploadedFiles.append(req.url().path());
            }
            return nullptr;
        });
        QVERIFY(fakeFolder.syncOnce());

        // The server keeps its versions, the old local copies become conflict files
        auto remoteState = fakeFolder.currentRemoteState();
        QCOMPARE(remoteState.find("parent/big/edited.xlsx")->contentChar, 'S');
        QCOMPARE(remoteState.find("parent/big/restored.xlsx")->contentChar, 'S');
        QCOMPARE(remoteState.find("parent/big/sub/edited.txt")->contentChar, 'L');
        QCOMPARE(remoteState.find("parent/big/sub/restored.txt")->contentChar, 'a');
        QCOMPARE(remoteState.find("parent/big/sub/restored.txt")->size, 100);
        for (const auto &uploadedFile : std::as_const(uploadedFiles)) {
            QVERIFY2(uploadedFile.contains("(conflicted copy") || uploadedFile.endsWith("parent/big/sub/edited.txt"), qPrintable(uploadedFile));
        }

        localState = fakeFolder.currentLocalState();
        const auto bigFolder = localState.find("parent/big");
        const auto subFolder = localState.find("parent/big/sub");
        QVERIFY(bigFolder);
        QVERIFY(subFolder);
        const auto countConflicts = [](const FileInfo &dir) {
            return std::count_if(dir.children.cbegin(), dir.children.cend(), [](const FileInfo &item) {
                return item.name.contains("(conflicted copy");
            });
        };
        QCOMPARE(countConflicts(*bigFolder), 2);
        QCOMPARE(countConflicts(*subFolder), 1);
        QCOMPARE(localState.find("parent/big/edited.xlsx")->contentChar, 'S');
        QCOMPARE(localState.find("parent/big/restored.xlsx")->contentChar, 'S');
        QCOMPARE(localState.find("parent/big/sub/restored.txt")->contentChar, 'a');
    }

    void testRestoreSubFolderForDataFingerPrint()
    {
        const auto mkcolVerb = QByteArray{"MKCOL"};
        FakeFolder fakeFolder{{}};
        fakeFolder.localModifier().mkdir("topFolder");
        fakeFolder.localModifier().mkdir("topFolder/subFolder");
        fakeFolder.localModifier().insert("topFolder/subFolder/a");
        fakeFolder.remoteModifier().extraDavProperties = "<oc:data-fingerprint>initial_finger_print</oc:data-fingerprint>";

        QVERIFY(fakeFolder.syncOnce());

        auto mkdirRequestsCounter = 0;
        fakeFolder.setServerOverride([&mkdirRequestsCounter, mkcolVerb](QNetworkAccessManager::Operation, const QNetworkRequest &req, QIODevice *device)
                                         -> QNetworkReply * {
            Q_UNUSED(device)

            if (req.attribute(QNetworkRequest::CustomVerbAttribute) == mkcolVerb) {
                ++mkdirRequestsCounter;
            }
            qDebug() << req.attribute(QNetworkRequest::CustomVerbAttribute);

            return nullptr;
        });

        fakeFolder.syncEngine().journal()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList,
                                                                QStringList() << QLatin1String("topFolder"));
        fakeFolder.remoteModifier().extraDavProperties = "<oc:data-fingerprint>changed_finger_print</oc:data-fingerprint>";

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(mkdirRequestsCounter, 0);
    }
};

QTEST_GUILESS_MAIN(TestSelectiveSync)
#include "testselectivesync.moc"
