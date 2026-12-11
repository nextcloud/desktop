/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "folderman.h"
#include "syncenginetestutils.h"

#include <QApplication>
#include <QMessageBox>
#include <QPushButton>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestLeaveShare : public QObject
{
    Q_OBJECT

    const QString _name = u"notes & plans.txt"_s;
    const QString _remotePath = u"team/"_s + _name;
    QTemporaryDir _config;
    QTemporaryDir _mount;
    FileInfo _remote;
    SyncJournalFileRecord _share;
    std::unique_ptr<FakeFolder> _server;
    Folder *_folder = nullptr;
    QStringList _deletes;

    static QMessageBox *prompt()
    {
        return qobject_cast<QMessageBox *>(QApplication::activeModalWidget());
    }

    void leaveShare()
    {
        FolderMan::instance()->leaveShare(_folder->filePath(_name));
    }

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(_config.isValid());
        QVERIFY(_mount.isValid());
        QStandardPaths::setTestModeEnabled(true);
        ConfigFile::setConfDir(_config.path());
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });

        _remote.mkdir(u"team"_s);
        _remote.insert(_name);
        const auto item = _remote.create(_remotePath, 64, 'W');
        QVERIFY(item);
        item->permissions.setPermission(RemotePermissions::CanRead);
        item->permissions.setPermission(RemotePermissions::IsShared);
        _share._path = _name.toUtf8();
        _share._fileId = item->fileId;
        _share._modtime = item->lastModified.toSecsSinceEpoch();
        _share._etag = item->etag;
        _share._type = ItemTypeFile;
        _share._isShared = true;
    }

    void init()
    {
        _server = std::make_unique<FakeFolder>(_remote);
        auto definition = folderDefinition(_mount.path());
        definition.targetPath = u"/team"_s;
        definition.paused = true;
        _folder = FolderMan::instance()->addFolder(&_server->accountState(), definition);
        QVERIFY(_folder);
        QVERIFY(_folder->journalDb()->setFileRecord(_share));
        _deletes.clear();
        _server->setServerOverride([this](auto op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (op == QNetworkAccessManager::DeleteOperation) {
                _deletes.append(getFilePathFromUrl(request.url()));
            }
            return nullptr;
        });
    }

    void cleanup()
    {
        FolderMan::instance()->unloadAndDeleteAllFolders();
        FolderMan::resetInstance();
        _server.reset();
    }

    void cleanupTestCase()
    {
        ConfigFile::setDeviceSourcesFactory({});
    }

    void skipsUnknownPath_data()
    {
        QTest::addColumn<QString>("path");
        QTest::newRow("outside sync folder") << _config.filePath(_name);
        QTest::newRow("missing journal entry") << QDir(QDir(_mount.path()).canonicalPath()).filePath(u"unknown.txt"_s);
    }

    void skipsUnknownPath()
    {
        QFETCH(QString, path);
        FolderMan::instance()->leaveShare(path);
        QVERIFY(!prompt());
        QVERIFY(_deletes.isEmpty());
    }

    void skipsIneligibleShare_data()
    {
        QTest::addColumn<SyncJournalFileRecord>("record");
        auto record = _share;
        record._fileId.clear();
        QTest::newRow("missing file ID") << record;
        record = _share;
        record._isShared = false;
        QTest::newRow("ordinary file") << record;
        record = _share;
        record._sharedByMe = true;
        QTest::newRow("outgoing share") << record;
        record = _share;
        record._e2eMangledName = "encrypted-name"_ba;
        QTest::newRow("encrypted child") << record;
        record = _share;
        record._e2eEncryptionStatus = SyncJournalFileRecord::EncryptionStatus::EncryptedMigratedV2_0;
        QTest::newRow("encrypted share") << record;
    }

    void skipsIneligibleShare()
    {
        QFETCH(SyncJournalFileRecord, record);
        QVERIFY(_folder->journalDb()->setFileRecord(record));
        leaveShare();
        QVERIFY(!prompt());
        QVERIFY(_deletes.isEmpty());
    }

    void cancellationKeepsShare_data()
    {
        QTest::addColumn<bool>("closeWindow");
        QTest::newRow("No") << false;
        QTest::newRow("close window") << true;
    }

    void cancellationKeepsShare()
    {
        QFETCH(bool, closeWindow);
        leaveShare();
        QVERIFY(prompt());
        QCOMPARE(prompt()->defaultButton(), prompt()->button(QMessageBox::No));
        if (closeWindow) {
            prompt()->close();
        } else {
            prompt()->button(QMessageBox::No)->click();
        }
        QVERIFY(_deletes.isEmpty());
        QVERIFY(_server->remoteModifier().find(_remotePath));
    }

    void confirmationAppliesOnlyToTheOriginalShare()
    {
        leaveShare();
        QVERIFY(prompt());
        auto replacement = _share;
        replacement._fileId += "-replacement"_ba;
        QVERIFY(_folder->journalDb()->setFileRecord(replacement));
        prompt()->button(QMessageBox::Yes)->click();
        QVERIFY(_deletes.isEmpty());
    }

    void confirmationLeavesSelectedShare()
    {
        const auto path = _folder->filePath(_name);
        FolderMan::instance()->leaveShare(path + u'/');
        QVERIFY(prompt());
        QVERIFY(prompt()->text().contains(QDir::toNativeSeparators(path)));
        prompt()->button(QMessageBox::Yes)->click();
        QCOMPARE(_deletes, QStringList{_remotePath});
        QVERIFY(!_server->remoteModifier().find(_remotePath));
        QVERIFY(_server->remoteModifier().find(_name));
        QVERIFY(_server->syncOnce());
        QCOMPARE(_server->currentLocalState(), _server->currentRemoteState());
    }
};

QTEST_MAIN(TestLeaveShare)
#include "testleaveshare.moc"
