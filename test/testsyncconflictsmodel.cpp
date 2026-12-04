/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "accountstate.h"
#include "configfile.h"
#include "folderman.h"
#include "gui/syncconflictsmodel.h"
#include "gui/systray.h"
#include "gui/tray/usermodel.h"
#include "syncfileitem.h"
#include "theme.h"

#include "syncenginetestutils.h"
#include "testhelper.h"

#include <QAbstractItemModelTester>
#include <QApplication>
#include <QDir>
#include <QFile>
#include <QFont>
#include <QLocale>
#include <QQmlApplicationEngine>
#include <QQmlComponent>
#include <QQuickItem>
#include <QQuickWindow>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QTest>

#include <memory>

using namespace Qt::StringLiterals;

namespace
{

QStringList findConflicts(const FileInfo &dir)
{
    QStringList conflicts;
    for (const auto &item : dir.children) {
        if (item.name.contains("(conflicted copy")) {
            conflicts.append(item.path());
        }
    }
    return conflicts;
}

QQuickItem *findTextItem(QQuickItem *parent, const QString &text)
{
    for (auto *const child : parent->childItems()) {
        if (child->property("text").toString() == text) {
            return child;
        }
        if (auto *const descendant = findTextItem(child, text)) {
            return descendant;
        }
    }
    return nullptr;
}

}

using namespace OCC;

class TestSyncConflictsModel : public QObject
{
    Q_OBJECT

private:
    QLocale _locale;

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void testSettingConflicts()
    {
        auto dir = QTemporaryDir {};
        ConfigFile::setConfDir(dir.path()); // we don't want to pollute the user's config file

        auto account = Account::create();
        auto url = QUrl{"http://example.com"};
        auto cred = new HttpCredentialsTest("testuser", "secret");
        account->setCredentials(cred);
        account->setUrl(url);
        url.setUserName(cred->user());

        auto newAccountState{AccountStatePtr{ new FakeAccountState{account}}};
        auto folderman = FolderMan::instance();
        QVERIFY(folderman);

        auto fakeFolder = FakeFolder{FileInfo::A12_B12_C12_S12()};

        QVERIFY(folderman->addFolder(newAccountState.data(), folderDefinition(fakeFolder.localPath())));

        QVERIFY(fakeFolder.syncOnce());

        fakeFolder.localModifier().appendByte("A/a2");
        fakeFolder.remoteModifier().appendByte("A/a2");
        fakeFolder.remoteModifier().appendByte("A/a2");

        QVERIFY(fakeFolder.syncOnce());

        OCC::ActivityList allConflicts;

        const auto conflicts = findConflicts(fakeFolder.currentLocalState().children["A"]);
        for (const auto &conflict : conflicts) {
            auto conflictActivity = OCC::Activity{};
            conflictActivity._file = fakeFolder.localPath() + conflict;
            conflictActivity._folder = fakeFolder.localPath();
            allConflicts.push_back(std::move(conflictActivity));
        }

        SyncConflictsModel model;
        QAbstractItemModelTester modelTester(&model);

        model.setConflictActivities(allConflicts);

        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ExistingFileName)), QString{"a2"});
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ExistingSize)), _locale.formattedDataSize(6));
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ConflictSize)), _locale.formattedDataSize(5));
        QVERIFY(!model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ExistingDate)).toString().isEmpty());
        QVERIFY(!model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ConflictDate)).toString().isEmpty());
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ExistingPreviewUrl)), QVariant::fromValue(QUrl{QStringLiteral("image://tray-image-provider/:/fileicon%1A/a2").arg(fakeFolder.localPath())}));
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ConflictPreviewUrl)), QVariant::fromValue(QUrl{QStringLiteral("image://tray-image-provider/:/fileicon%1%2").arg(fakeFolder.localPath(), conflicts.constFirst())}));
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ExistingSelected)), false);
        QCOMPARE(model.data(model.index(0), static_cast<int>(SyncConflictsModel::SyncConflictRoles::ConflictSelected)), false);
    }

    void testConflictRowsFitEnlargedText()
    {
        const auto configDir = QTemporaryDir{};
        QVERIFY(configDir.isValid());
        ConfigFile::setConfDir(configDir.path());

        const auto localDir = QTemporaryDir{};
        QVERIFY(localDir.isValid());
        auto account = Account::create();
        account->setUrl(QUrl(u"https://example.com"_s));
        account->setCredentials(new HttpCredentialsTest("testuser", "secret"));
        const auto accountState = AccountStatePtr{new FakeAccountState{account}};
        auto *const folderMan = FolderMan::instance();
        auto *const folder = folderMan->addFolder(accountState.data(), folderDefinition(localDir.path()));
        QVERIFY(folder);
        const auto removeFolder = qScopeGuard([folderMan, folder] {
            folderMan->removeFolder(folder);
        });

        const auto firstFile = u"first.txt"_s;
        const auto secondFile = u"second.txt"_s;
        const auto conflictPaths = QStringList{
            u"first (conflicted copy 2026-12-04 181512).txt"_s,
            u"second (conflicted copy 2026-12-04 181512).txt"_s,
        };
        const auto fileNames = QStringList{firstFile, secondFile} + conflictPaths;
        const auto firstFileContents = QByteArray("first file contents");
        for (const auto &fileName : fileNames) {
            auto file = QFile(QDir(localDir.path()).filePath(fileName));
            QVERIFY(file.open(QIODevice::WriteOnly));
            const auto contents = fileName == firstFile ? firstFileContents : fileName.toUtf8();
            QCOMPARE(file.write(contents), contents.size());
        }

        auto activities = ActivityList{};
        for (const auto &path : conflictPaths) {
            auto activity = Activity{};
            activity._file = path;
            activity._folder = folder->alias();
            activities.append(std::move(activity));
        }

        const auto defaultFont = QApplication::font();
        const auto resetFont = qScopeGuard([&defaultFont] {
            QApplication::setFont(defaultFont);
        });
        constexpr auto enlargedFontPixels = 24;
        auto enlargedFont = defaultFont;
        enlargedFont.setPixelSize(enlargedFontPixels);
        QApplication::setFont(enlargedFont);

        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        qmlRegisterType<SyncConflictsModel>("com.nextcloud.desktopclient", 1, 0, "SyncConflictsModel");
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", Theme::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", UserModel::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Systray", Systray::instance());
        Systray::instance()->createTrayEngine();
        auto component = QQmlComponent(Systray::instance()->trayEngine(), QUrl(u"qrc:/qml/src/gui/ResolveConflictsDialog.qml"_s));
        constexpr auto dialogHeightForTwoRows = 600;
        const auto initialProperties = QVariantMap{
            {u"allConflicts"_s, QVariant::fromValue(activities)},
            {u"height"_s, dialogHeightForTwoRows},
        };
        const auto dialogObject = std::unique_ptr<QObject>(component.createWithInitialProperties(initialProperties));
        auto *const dialog = qobject_cast<QQuickWindow *>(dialogObject.get());
        QVERIFY2(dialog, qPrintable(component.errorString()));
        QVERIFY(QTest::qWaitForWindowExposed(dialog));

        auto *const content = dialog->contentItem();
        const auto firstFileSizeText = _locale.formattedDataSize(firstFileContents.size());
        QTRY_VERIFY(findTextItem(content, firstFileSizeText));
        QTRY_VERIFY(findTextItem(content, secondFile));
        auto *const firstFileSize = findTextItem(content, firstFileSizeText);
        auto *const secondFileName = findTextItem(content, secondFile);
        QVERIFY(firstFileSize->property("font").value<QFont>().pixelSize() >= enlargedFontPixels);

        const auto firstFileSizeBounds = firstFileSize->mapRectToItem(content, firstFileSize->boundingRect());
        const auto secondFileNameBounds = secondFileName->mapRectToItem(content, secondFileName->boundingRect());
        QVERIFY2(firstFileSizeBounds.bottom() <= secondFileNameBounds.top(), "The first conflict size label overlaps the second row");
    }
};

QTEST_MAIN(TestSyncConflictsModel)
#include "testsyncconflictsmodel.moc"
