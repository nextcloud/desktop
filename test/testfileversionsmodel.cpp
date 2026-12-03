/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QBuffer>
#include <QFile>
#include <QGuiApplication>
#include <QQuickItem>
#include <QQuickWindow>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTest>

#include "configfile.h"
#include "filedetails/fileversionsmodel.h"
#include "folderman.h"
#include "socketapi/socketapi.h"
#include "socketapi/socketapi_p.h"
#include "syncenginetestutils.h"
#include "systray.h"
#include "testhelper.h"
#include "theme.h"
#include "tray/usermodel.h"

using namespace Qt::StringLiterals;
using namespace OCC;

namespace
{
constexpr auto versionsCollectionPathC = "/owncloud/remote.php/dav/versions/admin/versions/42";
constexpr auto restoreTargetPathC = "/owncloud/remote.php/dav/versions/admin/restore/target";
constexpr auto currentVersionModtime = 1700000300;

QByteArray versionResponse(const QByteArray &versionId, const QByteArray &lastModified, const QByteArray &size, const QByteArray &extraProperties = {})
{
    return "<d:response><d:href>" + QByteArray(versionsCollectionPathC) + "/" + versionId + "</d:href>"
           "<d:propstat><d:prop>"
           "<d:getlastmodified>" + lastModified + "</d:getlastmodified>"
           "<d:getcontentlength>" + size + "</d:getcontentlength>"
           + extraProperties +
           "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>"
           "</d:response>";
}

// Versions as listed by a current server: the current version (with its author), a labeled
// version by another user, and a version from before labels and authors existed.
// The entries are deliberately not sorted by date.
QByteArray versionsListing()
{
    return "<?xml version=\"1.0\"?>"
           "<d:multistatus xmlns:d=\"DAV:\" xmlns:nc=\"http://nextcloud.org/ns\">"
           "<d:response><d:href>" + QByteArray(versionsCollectionPathC) + "/</d:href>"
           "<d:propstat><d:prop><d:getlastmodified>Tue, 14 Nov 2023 22:18:20 GMT</d:getlastmodified></d:prop>"
           "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
           + versionResponse("1700000000", "Tue, 14 Nov 2023 22:13:20 GMT", "100")
           + versionResponse("1700000300", "Tue, 14 Nov 2023 22:18:20 GMT", "300",
                             "<nc:version-author>admin</nc:version-author>")
           + versionResponse("1700000200", "Tue, 14 Nov 2023 22:16:40 GMT", "200",
                             "<nc:version-label>Final draft</nc:version-label><nc:version-author>alice</nc:version-author>")
           + "</d:multistatus>";
}

QStringList menuItemsFor(const QString &localPath)
{
    QBuffer buffer;
    buffer.open(QIODevice::WriteOnly);
    SocketListener socketListener(&buffer);
    auto *listener = &socketListener;
    const auto invoked = QMetaObject::invokeMethod(FolderMan::instance()->socketApi(),
                                                   "command_GET_MENU_ITEMS",
                                                   Qt::DirectConnection,
                                                   QGenericArgument("QString", &localPath),
                                                   QGenericArgument("OCC::SocketListener*", &listener));
    if (!invoked) {
        return {};
    }
    return QString::fromUtf8(buffer.data()).split(u'\n', Qt::SkipEmptyParts);
}

bool hasVersionsMenuItem(const QStringList &menuItems)
{
    return std::any_of(menuItems.cbegin(), menuItems.cend(), [](const QString &item) {
        return item.startsWith("MENU_ITEM:FILE_VERSIONS::"_L1);
    });
}
}

class TestFileVersionsModel : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    std::unique_ptr<FakeFolder> _fakeFolder;
    QPointer<Folder> _folder;
    QList<QNetworkRequest> _versionRequests;
    QByteArray _propfindBody;
    int _moveStatus = 0;

    [[nodiscard]] QString localPath(const QString &relativePath) const
    {
        return _fakeFolder->localPath() + relativePath;
    }

    void setFileRecord(const QByteArray &path, ItemType type, const QByteArray &fileId, const QByteArray &permissions = "WDNVR")
    {
        SyncJournalFileRecord record;
        record._path = path;
        record._fileId = fileId;
        record._inode = qHash(path);
        record._modtime = currentVersionModtime;
        record._type = type;
        record._etag = "etag"_ba;
        record._remotePerm = RemotePermissions::fromDbValue(permissions);
        QVERIFY(_folder->journalDb()->setFileRecord(record));
    }

    // A file outside of sync folders, like a File Provider item, whose modification time is the current version's.
    [[nodiscard]] QString fileOutsideSyncFolders() const
    {
        const auto path = _configDir.filePath(u"report.odt"_s);
        QFile file(path);
        if (!file.open(QIODevice::WriteOnly) || !file.setFileTime(QDateTime::fromSecsSinceEpoch(currentVersionModtime), QFileDevice::FileModificationTime)) {
            return {};
        }
        return path;
    }

    void setVersioningCapability(bool available)
    {
        _fakeFolder->account()->setCapabilities({{u"files"_s, QVariantMap{{u"versioning"_s, available}}}});
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());

        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", UserModel::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", Theme::instance());
        qmlRegisterType<FileVersionsModel>("com.nextcloud.desktopclient", 1, 0, "FileVersionsModel");
        Systray::instance()->createTrayEngine();
        QVERIFY(Systray::instance()->trayEngine());
    }

    void init()
    {
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });
        FolderMan::resetInstance();
        _fakeFolder = std::make_unique<FakeFolder>(FileInfo{});
        _folder = FolderMan::instance()->addFolder(&_fakeFolder->accountState(), folderDefinition(_fakeFolder->localPath()));
        QVERIFY(_folder);
        _folder->setSyncPaused(true);
        setVersioningCapability(true);

        _fakeFolder->localModifier().mkdir(u"A"_s);
        _fakeFolder->localModifier().insert(u"A/report.odt"_s);
        _fakeFolder->localModifier().insert(u"A/local-only.txt"_s);
        setFileRecord("A", ItemTypeDirectory, "41oc123xyz987e");
        setFileRecord("A/report.odt", ItemTypeFile, "42oc123xyz987e");

        _versionRequests.clear();
        _propfindBody.clear();
        _moveStatus = 0;
        _fakeFolder->setServerOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *outgoingData) -> QNetworkReply * {
            if (!request.url().path().startsWith("/owncloud/remote.php/dav/versions/"_L1)) {
                return nullptr;
            }
            _versionRequests.append(request);
            const auto verb = request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb == "PROPFIND") {
                _propfindBody = outgoingData ? outgoingData->peek(outgoingData->size()) : QByteArray();
                auto reply = new FakePropfindReply(versionsListing(), op, request, this);
                reply->open(QIODevice::ReadOnly);
                return reply;
            }
            if (verb == "MOVE" && _moveStatus != 0) {
                return new FakeErrorReply(op, request, this, _moveStatus);
            }
            return new FakePayloadReply(op, request, {}, this);
        });
    }

    void cleanup()
    {
        FolderMan::instance()->unloadAndDeleteAllFolders();
        _fakeFolder.reset();
        ConfigFile::setDeviceSourcesFactory({});
    }

    void testVersionFromPropfindEntry_data()
    {
        QTest::addColumn<QString>("href");
        QTest::addColumn<QVariantMap>("properties");
        QTest::addColumn<bool>("isVersion");
        QTest::addColumn<QString>("versionId");
        QTest::addColumn<qint64>("size");
        QTest::addColumn<QString>("author");
        QTest::addColumn<QString>("label");

        const QString collection = QString::fromLatin1(versionsCollectionPathC);
        const QVariantMap complete{
            {u"getlastmodified"_s, u"Tue, 14 Nov 2023 22:13:20 GMT"_s},
            {u"getcontentlength"_s, u"1234"_s},
            {u"version-author"_s, u"alice"_s},
            {u"version-label"_s, u"Final draft"_s},
        };
        const QVariantMap withoutMetadata{
            {u"getlastmodified"_s, u"Tue, 14 Nov 2023 22:13:20 GMT"_s},
            {u"getcontentlength"_s, u"1234"_s},
        };

        QTest::newRow("label and author") << collection + u"/1700000000"_s << complete << true << u"1700000000"_s << qint64(1234) << u"alice"_s
                                          << u"Final draft"_s;
        QTest::newRow("no label and author") << collection + u"/1700000000"_s << withoutMetadata << true << u"1700000000"_s << qint64(1234) << QString()
                                             << QString();
        QTest::newRow("non-numeric version id") << collection + u"/3sL0qQ8.abc"_s << withoutMetadata << true << u"3sL0qQ8.abc"_s << qint64(1234) << QString()
                                                << QString();
        auto invalidSize = withoutMetadata;
        invalidSize[u"getcontentlength"_s] = u"-1"_s;
        QTest::newRow("invalid size") << collection + u"/1700000000"_s << invalidSize << true << u"1700000000"_s << qint64(-1) << QString() << QString();

        QTest::newRow("collection itself") << collection << complete << false << QString() << qint64(-1) << QString() << QString();
        QTest::newRow("nested entry") << collection + u"/1700000000/child"_s << complete << false << QString() << qint64(-1) << QString() << QString();
        QTest::newRow("other file") << collection + u"0/1700000000"_s << complete << false << QString() << qint64(-1) << QString() << QString();
        auto missingDate = complete;
        missingDate.remove(u"getlastmodified"_s);
        QTest::newRow("missing date") << collection + u"/1700000000"_s << missingDate << false << QString() << qint64(-1) << QString() << QString();
        auto invalidDate = complete;
        invalidDate[u"getlastmodified"_s] = u"yesterday"_s;
        QTest::newRow("invalid date") << collection + u"/1700000000"_s << invalidDate << false << QString() << qint64(-1) << QString() << QString();
    }

    void testVersionFromPropfindEntry()
    {
        QFETCH(QString, href);
        QFETCH(QVariantMap, properties);
        QFETCH(bool, isVersion);

        QMap<QString, QString> propertyMap;
        for (auto it = properties.cbegin(); it != properties.cend(); ++it) {
            propertyMap.insert(it.key(), it.value().toString());
        }

        const auto version = FileVersionsModel::versionFromPropfindEntry(QString::fromLatin1(versionsCollectionPathC), href, propertyMap);
        QCOMPARE(version.has_value(), isVersion);
        if (!isVersion) {
            return;
        }

        QTEST(version->versionId, "versionId");
        QTEST(version->size, "size");
        QTEST(version->author, "author");
        QTEST(version->label, "label");
        QCOMPARE(version->modified, QDateTime::fromSecsSinceEpoch(1700000000, QTimeZone::UTC));
    }

    void testRequestUrls()
    {
        const auto account = Account::create();
        account->setUrl(QUrl(u"https://example.com/nextcloud"_s));
        account->setDavUser(u"jane doe"_s);

        const auto versionsUrl = FileVersionsModel::versionsUrl(account, "42");
        QCOMPARE(versionsUrl.toString(QUrl::FullyEncoded), u"https://example.com/nextcloud/remote.php/dav/versions/jane%20doe/versions/42"_s);
        QCOMPARE(FileVersionsModel::restoreDestination(account), u"/nextcloud/remote.php/dav/versions/jane doe/restore/target"_s);
    }

    void testListsVersionsNewestFirst()
    {
        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/report.odt"_s));
        QTRY_VERIFY(!model.busy());

        QCOMPARE(model.errorMessage(), QString());
        QCOMPARE(model.fileName(), u"report.odt"_s);
        QVERIFY(model.canRestore());
        QCOMPARE(_versionRequests.size(), 1);
        QCOMPARE(_versionRequests.first().url().path(), QString::fromLatin1(versionsCollectionPathC));
        QCOMPARE(_versionRequests.first().rawHeader("Depth"), "1"_ba);
        QVERIFY(_propfindBody.contains("<version-label xmlns=\"http://nextcloud.org/ns\" />"));
        QVERIFY(_propfindBody.contains("<version-author xmlns=\"http://nextcloud.org/ns\" />"));
        QVERIFY(_propfindBody.contains("<d:getlastmodified />"));

        QCOMPARE(model.rowCount(), 3);
        const auto versions = model.versions();
        QCOMPARE(versions.at(0).versionId, u"1700000300"_s);
        QCOMPARE(versions.at(1).versionId, u"1700000200"_s);
        QCOMPARE(versions.at(2).versionId, u"1700000000"_s);

        const auto row = [&model](int row, int role) {
            return model.data(model.index(row), role);
        };
        QCOMPARE(row(0, FileVersionsModel::IsCurrentRole).toBool(), true);
        QCOMPARE(row(1, FileVersionsModel::IsCurrentRole).toBool(), false);
        QCOMPARE(row(2, FileVersionsModel::IsCurrentRole).toBool(), false);
        QCOMPARE(row(0, FileVersionsModel::AuthorRole).toString(), u"You"_s);
        QCOMPARE(row(1, FileVersionsModel::AuthorRole).toString(), u"alice"_s);
        QCOMPARE(row(2, FileVersionsModel::AuthorRole).toString(), QString());
        QCOMPARE(row(1, FileVersionsModel::LabelRole).toString(), u"Final draft"_s);
        QCOMPARE(row(2, FileVersionsModel::LabelRole).toString(), QString());
        QCOMPARE(row(2, FileVersionsModel::SizeTextRole).toString(), Utility::octetsToString(100));
        QCOMPARE(row(2, FileVersionsModel::ModifiedTextRole).toString(),
                 QLocale().toString(QDateTime::fromSecsSinceEpoch(1700000000).toLocalTime(), QLocale::ShortFormat));
        QCOMPARE(row(3, FileVersionsModel::LabelRole), QVariant());
    }

    void testNoRequestWithoutVersioningCapability()
    {
        setVersioningCapability(false);

        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/report.odt"_s));

        QVERIFY(!model.busy());
        QVERIFY(!model.errorMessage().isEmpty());
        QCOMPARE(model.rowCount(), 0);
        QVERIFY(_versionRequests.isEmpty());
    }

    void testNoRequestForUnsyncedFile()
    {
        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/local-only.txt"_s));
        QVERIFY(!model.errorMessage().isEmpty());
        QVERIFY(!model.canRestore());

        model.setLocalPath(_configDir.filePath(u"outside.txt"_s));
        QVERIFY(!model.errorMessage().isEmpty());
        QCOMPARE(model.rowCount(), 0);
        QVERIFY(_versionRequests.isEmpty());
    }

    void testListingError()
    {
        _fakeFolder->setServerOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            _versionRequests.append(request);
            return new FakeErrorReply(op, request, this, 404);
        });

        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/report.odt"_s));
        QTRY_VERIFY(!model.busy());

        QCOMPARE(_versionRequests.size(), 1);
        QVERIFY(!model.errorMessage().isEmpty());
        QCOMPARE(model.rowCount(), 0);
    }

    void testRestoreMovesVersionAndSchedulesSync()
    {
        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/report.odt"_s));
        QTRY_VERIFY(!model.busy());
        QCOMPARE(model.rowCount(), 3);
        _versionRequests.clear();

        model.restoreVersion(0);
        model.restoreVersion(-1);
        model.restoreVersion(model.rowCount());
        QVERIFY(_versionRequests.isEmpty());

        QSignalSpy restoredSpy(&model, &FileVersionsModel::versionRestored);
        model.restoreVersion(1);
        QVERIFY(model.busy());
        QTRY_COMPARE(restoredSpy.count(), 1);
        QVERIFY(!model.busy());

        QCOMPARE(_versionRequests.size(), 1);
        const auto &request = _versionRequests.first();
        QCOMPARE(request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray(), "MOVE"_ba);
        QCOMPARE(request.url().path(), QString::fromLatin1(versionsCollectionPathC) + u"/1700000200"_s);
        QCOMPARE(request.rawHeader("Destination"), QByteArray(restoreTargetPathC));
        QCOMPARE(model.errorMessage(), QString());
        QVERIFY(!model.statusMessage().isEmpty());

        SyncJournalFileRecord parentRecord;
        QVERIFY(_folder->journalDb()->getFileRecord(u"A"_s, &parentRecord));
        QCOMPARE(parentRecord._etag, "_invalid_"_ba);

        // A sync that was already running when the version was restored does not reload the list.
        Q_EMIT _folder->syncFinished({});
        QVERIFY(!model.busy());
        QVERIFY(!model.statusMessage().isEmpty());
        QCOMPARE(_versionRequests.size(), 1);

        Q_EMIT _folder->syncStarted();
        Q_EMIT _folder->syncFinished({});
        QTRY_VERIFY(!model.busy());
        QCOMPARE(model.statusMessage(), QString());
        QCOMPARE(_versionRequests.size(), 2);
        QCOMPARE(_versionRequests.last().attribute(QNetworkRequest::CustomVerbAttribute).toByteArray(), "PROPFIND"_ba);
    }

    void testRestoreError()
    {
        _moveStatus = 403;

        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/report.odt"_s));
        QTRY_VERIFY(!model.busy());

        QSignalSpy restoredSpy(&model, &FileVersionsModel::versionRestored);
        model.restoreVersion(2);
        QTRY_VERIFY(!model.busy());

        QVERIFY(!model.errorMessage().isEmpty());
        QCOMPARE(model.statusMessage(), QString());
        QCOMPARE(restoredSpy.count(), 0);
        QCOMPARE(model.rowCount(), 3);

        SyncJournalFileRecord parentRecord;
        QVERIFY(_folder->journalDb()->getFileRecord(u"A"_s, &parentRecord));
        QCOMPARE(parentRecord._etag, "etag"_ba);
    }

    void testNoRestoreWithoutWritePermission()
    {
        setFileRecord("A/report.odt", ItemTypeFile, "42oc123xyz987e", "DNVR");

        FileVersionsModel model;
        model.setLocalPath(localPath(u"A/report.odt"_s));
        QTRY_VERIFY(!model.busy());
        QCOMPARE(model.rowCount(), 3);
        QVERIFY(!model.canRestore());
        _versionRequests.clear();

        model.restoreVersion(1);
        QVERIFY(!model.busy());
        QVERIFY(_versionRequests.isEmpty());
    }

    void testListsAndRestoresVersionsOfFileOutsideSyncFolders()
    {
        const auto filePath = fileOutsideSyncFolders();
        QVERIFY(!filePath.isEmpty());

        FileVersionsModel model;
        model.setLocalPath(filePath);
        QVERIFY(!model.errorMessage().isEmpty());
        model.setAccountState(&_fakeFolder->accountState());
        model.setFileId(u"42"_s);
        QTRY_VERIFY(!model.busy());

        QCOMPARE(model.errorMessage(), QString());
        QCOMPARE(model.fileName(), u"report.odt"_s);
        QVERIFY(model.canRestore());
        QCOMPARE(_versionRequests.size(), 1);
        QCOMPARE(_versionRequests.first().url().path(), QString::fromLatin1(versionsCollectionPathC));
        QCOMPARE(model.rowCount(), 3);
        QCOMPARE(model.data(model.index(0), FileVersionsModel::IsCurrentRole).toBool(), true);
        QCOMPARE(model.data(model.index(1), FileVersionsModel::IsCurrentRole).toBool(), false);
        _versionRequests.clear();

        QSignalSpy restoredSpy(&model, &FileVersionsModel::versionRestored);
        model.restoreVersion(1);
        QTRY_COMPARE(restoredSpy.count(), 1);
        QTRY_VERIFY(!model.busy());

        // The list is reloaded right away, with the restored version as the current one.
        QCOMPARE(_versionRequests.size(), 2);
        QCOMPARE(_versionRequests.at(0).attribute(QNetworkRequest::CustomVerbAttribute).toByteArray(), "MOVE"_ba);
        QCOMPARE(_versionRequests.at(0).url().path(), QString::fromLatin1(versionsCollectionPathC) + u"/1700000200"_s);
        QCOMPARE(_versionRequests.at(1).attribute(QNetworkRequest::CustomVerbAttribute).toByteArray(), "PROPFIND"_ba);
        QVERIFY(!model.statusMessage().isEmpty());
        QCOMPARE(model.versions().at(1).versionId, u"1700000200"_s);
        QCOMPARE(model.data(model.index(0), FileVersionsModel::IsCurrentRole).toBool(), false);
        QCOMPARE(model.data(model.index(1), FileVersionsModel::IsCurrentRole).toBool(), true);
    }

    void testNoRequestForFileOutsideSyncFoldersWithoutFileId()
    {
        FileVersionsModel model;
        model.setLocalPath(fileOutsideSyncFolders());
        model.setAccountState(&_fakeFolder->accountState());

        QVERIFY(!model.busy());
        QVERIFY(!model.errorMessage().isEmpty());
        QCOMPARE(model.rowCount(), 0);
        QVERIFY(_versionRequests.isEmpty());
    }

    void testDialogForFileOutsideSyncFolders()
    {
        const auto filePath = fileOutsideSyncFolders();
        QVERIFY(!filePath.isEmpty());

        const auto findDialog = [&filePath]() -> QQuickWindow * {
            const auto windows = QGuiApplication::topLevelWindows();
            for (const auto window : windows) {
                if (window->property("localPath").toString() == filePath) {
                    return qobject_cast<QQuickWindow *>(window);
                }
            }
            return nullptr;
        };

        Systray::instance()->createFileVersionsDialog(filePath, nullptr, u"42"_s);
        Systray::instance()->createFileVersionsDialog(filePath, &_fakeFolder->accountState(), {});
        QVERIFY(!findDialog());

        Systray::instance()->createFileVersionsDialog(filePath, &_fakeFolder->accountState(), u"42"_s);
        QPointer<QQuickWindow> dialog = findDialog();
        QVERIFY(dialog);
        QCOMPARE(dialog->title(), u"Previous versions of report.odt"_s);

        const auto list = dialog->findChild<QQuickItem *>(u"fileVersionsList"_s);
        QVERIFY(list);
        QTRY_COMPARE(list->property("count").toInt(), 3);
        // All initial properties are applied before the versions are requested once.
        QCOMPARE(_versionRequests.size(), 1);

        dialog->close();
        QTRY_VERIFY(!dialog);
    }

    void testMenuEntryForSyncedFilesOnly()
    {
        QVERIFY(hasVersionsMenuItem(menuItemsFor(localPath(u"A/report.odt"_s))));

        const auto localOnlyItems = menuItemsFor(localPath(u"A/local-only.txt"_s));
        QVERIFY(localOnlyItems.contains("GET_MENU_ITEMS:END"_L1));
        QVERIFY(!hasVersionsMenuItem(localOnlyItems));
        QVERIFY(!hasVersionsMenuItem(menuItemsFor(localPath(u"A"_s))));

        setVersioningCapability(false);
        QVERIFY(!hasVersionsMenuItem(menuItemsFor(localPath(u"A/report.odt"_s))));
        setVersioningCapability(true);

        SyncJournalFileRecord record;
        QVERIFY(_folder->journalDb()->getFileRecord(u"A/report.odt"_s, &record));
        record._e2eEncryptionStatus = SyncJournalFileRecord::EncryptionStatus::EncryptedMigratedV2_0;
        QVERIFY(_folder->journalDb()->setFileRecord(record));
        QVERIFY(!hasVersionsMenuItem(menuItemsFor(localPath(u"A/report.odt"_s))));
    }

    void testDialogRestoresVersionAfterConfirmation()
    {
        const auto filePath = localPath(u"A/report.odt"_s);
        Systray::instance()->createFileVersionsDialog(filePath);

        QPointer<QQuickWindow> dialog;
        const auto windows = QGuiApplication::topLevelWindows();
        for (const auto window : windows) {
            if (window->property("localPath").toString() == filePath) {
                dialog = qobject_cast<QQuickWindow *>(window);
            }
        }
        QVERIFY(dialog);
        QVERIFY(dialog->isVisible());
        QCOMPARE(dialog->title(), u"Previous versions of report.odt"_s);

        const auto list = dialog->findChild<QQuickItem *>(u"fileVersionsList"_s);
        QVERIFY(list);
        QTRY_COMPARE(list->property("count").toInt(), 3);

        QQuickItem *delegate = nullptr;
        QVERIFY(QMetaObject::invokeMethod(list, "itemAtIndex", Q_RETURN_ARG(QQuickItem *, delegate), Q_ARG(int, 1)));
        QVERIFY(delegate);
        QCOMPARE(delegate->property("label").toString(), u"Final draft"_s);

        const auto confirmation = dialog->findChild<QObject *>(u"restoreConfirmation"_s);
        QVERIFY(confirmation);
        _versionRequests.clear();
        QVERIFY(QMetaObject::invokeMethod(delegate, "restoreRequested", Q_ARG(int, 1), Q_ARG(QString, delegate->property("modifiedText").toString())));
        QVERIFY(confirmation->property("opened").toBool() || confirmation->property("visible").toBool());
        QVERIFY(_versionRequests.isEmpty());

        QVERIFY(QMetaObject::invokeMethod(confirmation, "accept"));
        QTRY_COMPARE(_versionRequests.size(), 1);
        QCOMPARE(_versionRequests.first().url().path(), QString::fromLatin1(versionsCollectionPathC) + u"/1700000200"_s);

        dialog->close();
        QTRY_VERIFY(!dialog);
    }

    void testVersionsCommandOpensDialogForSyncFolderPaths()
    {
        QSignalSpy commandSpy(FolderMan::instance()->socketApi(), &SocketApi::fileVersionsCommandReceived);
        const auto sendCommand = [](const QString &path) {
            SocketListener *listener = nullptr;
            return QMetaObject::invokeMethod(FolderMan::instance()->socketApi(),
                                             "command_FILE_VERSIONS",
                                             Qt::DirectConnection,
                                             QGenericArgument("QString", &path),
                                             QGenericArgument("OCC::SocketListener*", &listener));
        };

        QVERIFY(sendCommand(localPath(u"A/report.odt"_s)));
        QCOMPARE(commandSpy.count(), 1);
        QCOMPARE(commandSpy.first().first().toString(), QDir::cleanPath(localPath(u"A/report.odt"_s)));

        QVERIFY(sendCommand(_configDir.filePath(u"outside.txt"_s)));
        QCOMPARE(commandSpy.count(), 1);
    }
};

QTEST_MAIN(TestFileVersionsModel)
#include "testfileversionsmodel.moc"
