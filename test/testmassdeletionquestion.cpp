/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "folderman.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

#include <QApplication>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QWidget>
#include <QtTest>

using namespace OCC;

class TestMassDeletionQuestion : public QObject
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

    void testWindowStaysOnTopWithoutCloseButton()
    {
        FakeFolder fakeFolder{FileInfo{}};
        const auto cleanupFolders = qScopeGuard([] {
            FolderMan::instance()->unloadAndDeleteAllFolders();
        });
        const auto folder = FolderMan::instance()->addFolder(&fakeFolder.accountState(), folderDefinition(fakeFolder.localPath()));
        QVERIFY(folder);

        Q_EMIT folder->syncEngine().aboutToRemoveAllFiles(SyncFileItem::Down, [](bool) { });

        const auto question = QApplication::activeModalWidget();
        QVERIFY(question);
        QVERIFY(question->windowFlags().testFlag(Qt::WindowStaysOnTopHint));
        QVERIFY(!question->windowFlags().testFlag(Qt::WindowCloseButtonHint));
    }
};

QTEST_MAIN(TestMassDeletionQuestion)
#include "testmassdeletionquestion.moc"
