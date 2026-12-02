/*
 * SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QtTest>
#include <QStandardPaths>
#include <QAbstractItemModelTester>
#include <theme.h>

#include "accountstate.h"
#include "folderman.h"
#include "folderstatusdelegate.h"
#include "folderstatusmodel.h"
#include "logger.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

using namespace OCC;
using namespace OCC::Utility;

class TestFolderStatusModel : public QObject
{
    Q_OBJECT

    QPointer<FolderMan> _folderMan;

public:

private Q_SLOTS:
    void initTestCase()
    {
        Logger::instance()->setLogFlush(true);
        Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);

        _folderMan = FolderMan::instance();
    }

    void testEmptyModel()
    {
        FolderStatusModel test;
        QAbstractItemModelTester tester{&test, QAbstractItemModelTester::FailureReportingMode::QtTest};
        tester.setUseFetchMore(true);

        QCOMPARE(test.columnCount(), 1);
        QCOMPARE(test.rowCount(), 1);
        QVERIFY(test.flags({}) == Qt::ItemFlags{});
        QCOMPARE(test.classify({}), FolderStatusModel::ItemType::AddButton);
        QCOMPARE(test.classify(test.index(0)), FolderStatusModel::ItemType::AddButton);
        QVERIFY(test.data(test.index(0), Qt::ToolTipRole).toString().startsWith(QStringLiteral("You need to be connected")));
        QVERIFY(!test.canFetchMore({}));
        QVERIFY(!test.canFetchMore(test.index(0)));
        QVERIFY(!test.hasChildren(test.index(0)));
    }

    void testModelWithAccount()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            QVERIFY(!test.isDirty());
        });
    }

    void testDirtyChangedEmittedOnSetAccountState()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            const QSignalSpy dirtySignalSpy{&test, &FolderStatusModel::dirtyChanged};
            test.setAccountState(accountState);
            QCOMPARE(dirtySignalSpy.count(), 1);
        });
    }

    void testModelRowsCount()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            const auto expectedRowsCount = Theme::instance()->singleSyncFolder() ? 1 : 2;
            QCOMPARE(test.rowCount(), expectedRowsCount);
        });
    }

    void testRowsChildrenConsistency()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            QVERIFY(test.hasChildren({}));
            QVERIFY(test.hasChildren(test.index(0)));
            if (!Theme::instance()->singleSyncFolder()) {
                QVERIFY(!test.hasChildren(test.index(1)));
            }
        });
    }

    void testClassify()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            QCOMPARE(test.classify({}), FolderStatusModel::ItemType::AddButton);
            QCOMPARE(test.classify(test.index(0)), FolderStatusModel::ItemType::RootFolder);
            QCOMPARE(test.classify(test.index(1)), FolderStatusModel::ItemType::AddButton);
        });
    }

    void testInfoForIndex()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            QCOMPARE(test.infoForIndex({}), nullptr);
            QVERIFY(nullptr != test.infoForIndex(test.index(0)));
            QCOMPARE(test.infoForIndex(test.index(1)), nullptr);
        });
    }

    void testSetDataCheckEmitsSignals()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            const QSignalSpy dataChangedSignalSpy{&test, &QAbstractItemModel::dataChanged};
            const QSignalSpy dirtySignalSpy{&test, &FolderStatusModel::dirtyChanged};
            QVERIFY(test.setData(test.index(0), Qt::CheckState::Checked, Qt::CheckStateRole));
            QVERIFY(dataChangedSignalSpy.count() > 0);
            QVERIFY(dirtySignalSpy.count() > 0);
            QVERIFY(test.isDirty());
            QCOMPARE(int(test._folders.front()._checked), int(Qt::Checked));
        });
    }

    void testSetDataRejectsIndicesWithoutInfo()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            QVERIFY(!test.setData(test.index(1), Qt::CheckState::Checked, Qt::CheckStateRole));
            QVERIFY(!test.setData({}, Qt::CheckState::Checked, Qt::CheckStateRole));
            QVERIFY(!test.isDirty());
        });
    }

    void testDataRolesForRootFolder()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            test.setAccountState(accountState);
            const auto rootIndex = test.index(0);
            QCOMPARE(test.data(rootIndex, FolderStatusDelegate::FolderAliasRole).toString(), folder->alias());
            QCOMPARE(test.data(rootIndex, FolderStatusDelegate::FolderAccountConnected).toBool(), true);
            QVERIFY(!test.data(rootIndex, Qt::CheckStateRole).isValid());
            QVERIFY(test.data(rootIndex, Qt::ToolTipRole).toString().contains(folder->path()));
        });
    }

    void testIndexForPath()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            test.setAccountState(accountState);
            QCOMPARE(test.indexForPath(folder, QString()), test.index(0));
            QVERIFY(!test.indexForPath(folder, QStringLiteral("no-such-folder")).isValid());
            QVERIFY(!test.indexForPath(nullptr, QString()).isValid());
        });
    }

    void testCanFetchMore()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            QVERIFY(!test.canFetchMore({}));
            QVERIFY(!test.canFetchMore(test.index(1)));
            QVERIFY(!test.canFetchMore(test.index(0)));
        });
    }

    void testResetAndFetchOnAddButton()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            const auto rowsBefore = test.rowCount();
            test.resetAndFetch(test.index(1));
            QCOMPARE(test.rowCount(), rowsBefore);
        });
    }

    void testFetchedSubfolders()
    {
        executeConsistencyModelTest([](const AccountState *accountState, Folder *folder, FolderStatusModel &test) {
            Q_UNUSED(folder);
            test.setAccountState(accountState);
            const auto rootIndex = test.index(0);
            QTRY_VERIFY_WITH_TIMEOUT(test._folders.front()._fetched, 15000);
            QCOMPARE(test.rowCount(rootIndex), 4);
            const auto firstSubIndex = test.index(0, 0, rootIndex);
            QVERIFY(firstSubIndex.isValid());
            QCOMPARE(test.classify(firstSubIndex), FolderStatusModel::ItemType::SubFolder);
            QCOMPARE(test.parent(firstSubIndex), rootIndex);
            QVERIFY(nullptr != test.infoForIndex(firstSubIndex));
            QVERIFY(test.data(firstSubIndex, Qt::DisplayRole).toString().startsWith(QStringLiteral("A12")));
            QVERIFY(test.data(firstSubIndex, FolderStatusModel::FileIdRole).isValid());
            QCOMPARE(test.data(firstSubIndex, Qt::CheckStateRole).toInt(), int(Qt::Checked));
            QVERIFY(test.hasChildren(firstSubIndex));

            QVERIFY(test.setData(firstSubIndex, Qt::CheckState::Unchecked, Qt::CheckStateRole));
            QCOMPARE(test.data(firstSubIndex, Qt::CheckStateRole).toInt(), int(Qt::Unchecked));
            QCOMPARE(int(test._folders.front()._checked), int(Qt::PartiallyChecked));

            QVERIFY(test.setData(firstSubIndex, Qt::CheckState::Checked, Qt::CheckStateRole));
            QCOMPARE(test.data(firstSubIndex, Qt::CheckStateRole).toInt(), int(Qt::Checked));
            QCOMPARE(int(test._folders.front()._checked), int(Qt::Checked));
        });
    }

private:
    static FakeFolder makeFakeFolder()
    {
        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};

        const auto account = fakeFolder.account();
        const auto capabilities = QVariantMap {
                                              {QStringLiteral("end-to-end-encryption"), QVariantMap {
                                                                                            {QStringLiteral("enabled"), true},
                                                                                            {QStringLiteral("api-version"), QString::number(2.0)},
                                                                                            }},
                                              };
        account->setCapabilities(capabilities);
        account->setCredentials(new FakeCredentials{fakeFolder.networkAccessManager()});
        account->setUrl(QUrl((QStringLiteral("owncloud://somehost/owncloud"))));
        return fakeFolder;
    }

    static OCC::FolderDefinition makeFolderDefinition(const QString &path) {
        auto folderDef = folderDefinition(path);
        folderDef.targetPath.clear();
        return folderDef;
    }

    static OCC::FolderDefinition makeFolderDefinition(const FakeFolder &folder) {
        return makeFolderDefinition(folder.localPath());
    }

    template <typename TestFunctor>
    static void executeFolderManTest(TestFunctor&& functor)
    {
        const auto fakeFolder = makeFakeFolder();
        const AccountStatePtr accountState{new FakeAccountState{fakeFolder.account()}};
        const auto folder = FolderMan::instance()->addFolder(accountState.get(),
                                                             makeFolderDefinition(fakeFolder));
        try {
            functor(accountState.get(), folder);
            if (folder) {
                FolderMan::instance()->removeFolder(folder);
            }
        }
        catch(...) {
            if (folder) {
                FolderMan::instance()->removeFolder(folder);
            }
            throw;
        }
    }

    template <typename TestFunctor>
    static void executeConsistencyModelTest(TestFunctor&& functor)
    {
        executeFolderManTest([functor](const AccountState *accountState, Folder *folder){
            FolderStatusModel test;
            QAbstractItemModelTester tester{&test, QAbstractItemModelTester::FailureReportingMode::QtTest};
            tester.setUseFetchMore(true);
            functor(accountState, folder, test);
        });
    }
};

QTEST_MAIN(TestFolderStatusModel)
#include "testfolderstatusmodel.moc"
