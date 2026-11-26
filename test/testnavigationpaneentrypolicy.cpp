/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "navigationpaneentrypolicy.h"

#include <QtTest>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestNavigationPaneEntryPolicy : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testIsLegacyEntryOfFolder_data()
    {
        QTest::addColumn<QString>("targetFolderPath");
        QTest::addColumn<QString>("iconPath");
        QTest::addColumn<QStringList>("folderPaths");
        QTest::addColumn<bool>("expected");

        const auto sync = uR"(C:\Users\user\sync)"_s;
        const auto work = uR"(D:\Sync\work)"_s;
        const auto icon = uR"(C:\Program Files\App\app.exe)"_s;

        QTest::newRow("synced folder") << sync << icon << QStringList{sync} << true;
        QTest::newRow("one of several folders") << work << icon << QStringList{sync, work} << true;
        QTest::newRow("separators, trailing separator, case") << uR"(c:\users\USER\sync\)"_s << icon << QStringList{u"C:/Users/user/sync"_s} << true;
        QTest::newRow("other folder") << work << icon << QStringList{sync} << false;
        QTest::newRow("folder with suffix") << sync + u" (3)"_s << icon << QStringList{sync} << false;
        QTest::newRow("no target") << QString() << icon << QStringList{sync} << false;
        QTest::newRow("no folders") << sync << icon << QStringList{} << false;
        QTest::newRow("empty folder path") << u"."_s << icon << QStringList{QString()} << false;
        QTest::newRow("quoted icon with index") << sync << uR"("D:\Old\App\APP.EXE",0)"_s << QStringList{sync} << true;
        QTest::newRow("shell icon") << sync << uR"(%SystemRoot%\system32\imageres.dll,-3)"_s << QStringList{sync} << false;
        QTest::newRow("no icon") << sync << QString() << QStringList{sync} << false;
        QTest::newRow("executable name in directory") << sync << u"C:/Icons/app.exe-icons/folder.ico,0"_s << QStringList{sync} << false;
        QTest::newRow("executable name as prefix") << sync << uR"(C:\Program Files\App\app.exe.bak)"_s << QStringList{sync} << false;
        QTest::newRow("forward slashes") << sync << u"C:/Program Files/App/app.exe"_s << QStringList{sync} << true;
        QTest::newRow("other executable") << sync << uR"(C:\Program Files\App\myapp.exe)"_s << QStringList{sync} << false;
    }

    void testIsLegacyEntryOfFolder()
    {
        QFETCH(QString, targetFolderPath);
        QFETCH(QString, iconPath);
        QFETCH(QStringList, folderPaths);
        QFETCH(bool, expected);

        QCOMPARE(NavigationPaneEntryPolicy::isLegacyEntryOfFolder(targetFolderPath, iconPath, u"app.exe"_s, folderPaths), expected);
    }
};

QTEST_GUILESS_MAIN(TestNavigationPaneEntryPolicy)
#include "testnavigationpaneentrypolicy.moc"
