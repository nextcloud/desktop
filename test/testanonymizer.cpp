/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>

#include "archive/anonymizer.h"

using namespace OCC;
using namespace Qt::StringLiterals;

class TestAnonymizer : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testUserConsistency()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        const auto first = anonymizer.anonymizeText(QStringLiteral("username"));
        const auto second = anonymizer.anonymizeText(QStringLiteral("username"));
        QCOMPARE(first, QStringLiteral("user1"));
        QCOMPARE(second, first);
    }

    void testUsersAreDistinct()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedUser(QStringLiteral("otheruser"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("username")), QStringLiteral("user1"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("otheruser")), QStringLiteral("user2"));
    }

    void testServerUrlHostRewritten()
    {
        Anonymizer anonymizer;
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("GET https://cloud.example.com/remote.php/dav")),
                 QStringLiteral("GET https://server1.example/remote.php/dav"));
    }

    void testIpv4SequentialLoopback()
    {
        Anonymizer anonymizer;
        const auto scrubbed = anonymizer.anonymizeText(QStringLiteral("from 192.168.1.5 and 192.168.1.5 and 10.9.8.7"));
        QCOMPARE(scrubbed, QStringLiteral("from 127.0.0.1 and 127.0.0.1 and 127.0.0.2"));
    }

    void testIpv6IsRemoved()
    {
        Anonymizer anonymizer;
        const auto scrubbed = anonymizer.anonymizeText(QStringLiteral("peer fe80::1ff:fe23:4567:890a done"));
        QVERIFY(!scrubbed.contains(QLatin1String("fe80::1ff:fe23:4567:890a")));
    }

    void testPathPerSegmentKeepsExtension()
    {
        Anonymizer anonymizer;
        QCOMPARE(anonymizer.anonymizePath(QStringLiteral("Photos/Taxes/Q3 Report.docx")), QStringLiteral("dir_1/dir_2/file_1.docx"));
    }

    void testPathSegmentsAreReused()
    {
        Anonymizer anonymizer;
        QCOMPARE(anonymizer.anonymizePath(QStringLiteral("Photos/a.txt")), QStringLiteral("dir_1/file_1.txt"));
        QCOMPARE(anonymizer.anonymizePath(QStringLiteral("Photos/b.txt")), QStringLiteral("dir_1/file_2.txt"));
    }

    void testAnonymizeTextIsIdempotent()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));
        const auto line = QStringLiteral("username on https://cloud.example.com from 192.168.1.5");
        const auto once = anonymizer.anonymizeText(line);
        const auto twice = anonymizer.anonymizeText(once);
        QCOMPARE(twice, once);
    }

    void testNoSeededValueLeaks()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));
        anonymizer.seedPath(QStringLiteral("/home/username/Nextcloud"));
        const auto line = QStringLiteral(
            "PROPFIND /home/username/Nextcloud/Photos/IMG.jpg on "
            "https://cloud.example.com by username from 192.168.1.5");
        const auto scrubbed = anonymizer.anonymizeText(line);
        QVERIFY(!scrubbed.contains(QLatin1String("username")));
        QVERIFY(!scrubbed.contains(QLatin1String("cloud.example.com")));
        QVERIFY(!scrubbed.contains(QLatin1String("192.168.1.5")));
    }

    void testMappingIsPopulated()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("username")), QStringLiteral("user1"));
        const auto table = anonymizer.mapping();
        QVERIFY(table.contains(QStringLiteral("username")));
        QCOMPARE(table.value(QStringLiteral("username")), QStringLiteral("user1"));
    }
    void testStructuralPathSegmentsKept()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("alice"));
        const auto scrubbed = anonymizer.anonymizePath(QStringLiteral("/Users/alice/Nextcloud/Taxes/Q3 Report.docx"));
        QCOMPARE(scrubbed, QStringLiteral("/Users/user1/dir_1/dir_2/file_1.docx"));
    }

    void testTrailingFolderClassifiedAsDirectory()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("alice"));
        // A sync root such as admin2 has no extension, so it must be a directory token, not a file.
        QCOMPARE(anonymizer.anonymizePath(QStringLiteral("/Users/alice/Nextcloud/data/admin2")), QStringLiteral("/Users/user1/dir_1/dir_2/dir_3"));
        QCOMPARE(anonymizer.anonymizePath(QStringLiteral("/Users/alice/Nextcloud/data/admin2/Media/photo.jpeg")),
                 QStringLiteral("/Users/user1/dir_1/dir_2/dir_3/dir_4/file_1.jpeg"));
    }

    void testWindowsDriveAndAppDataKept()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("alice"));
        const auto scrubbed = anonymizer.anonymizePath(QStringLiteral("C:/Users/alice/AppData/Roaming/Nextcloud/sync.log"));
        QCOMPARE(scrubbed, QStringLiteral("C:/Users/user1/AppData/Roaming/dir_1/file_1.log"));
    }

    void testApplicationNameAnonymized()
    {
        Anonymizer anonymizer;
        anonymizer.seedApplicationName(QStringLiteral("AcmeCloud"));
        const auto line = QStringLiteral("AcmeCloud started, folder /Users/x/AcmeCloud ready");
        const auto scrubbed = anonymizer.anonymizeText(line);
        QVERIFY(!scrubbed.contains(QLatin1String("AcmeCloud")));
        QVERIFY(scrubbed.contains(QLatin1String("app1")));
    }

    void testCppScopeResolutionNotTreatedAsIpv6()
    {
        Anonymizer anonymizer;
        const auto line = QStringLiteral("OCC::Application::ConfigVersionMigration FolderDefinition::maxSettingsVersion: 13");
        QCOMPARE(anonymizer.anonymizeText(line), line);
    }

    void testIpv6ScrubbedNextToCppScope()
    {
        Anonymizer anonymizer;
        const auto scrubbed = anonymizer.anonymizeText(QStringLiteral("OCC::Application peer fe80::1ff:fe23:4567:890a done"));
        QVERIFY(scrubbed.contains(QLatin1String("OCC::Application")));
        QVERIFY(!scrubbed.contains(QLatin1String("fe80::1ff:fe23:4567:890a")));
        QVERIFY(scrubbed.contains(QLatin1String("127.0.0.1")));
    }

    void testLongestSeededLiteralWins()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("admin"));
        anonymizer.seedUser(QStringLiteral("admin2"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("admin2 and admin")), QStringLiteral("user2 and user1"));
    }

    void testSeedNameReplacesQuotedFileName()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("photo.jpeg"), false);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("name: \"photo.jpeg\"")), QStringLiteral("name: \"file_1.jpeg\""));
    }

    void testSeedNameKeepsExtensionInsideTempFileName()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("photo.jpeg"), false);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/dir/.photo.jpeg.~424ec272")), QStringLiteral("/dir/.file_1.jpeg.~424ec272"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("myphoto.jpeg")), QStringLiteral("myphoto.jpeg"));
    }

    void testSeedNameWithoutDotNeedsDelimiter()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("data"), true);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("failed to read data")), QStringLiteral("failed to read data"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("metadata")), QStringLiteral("metadata"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/files/data/x")), QStringLiteral("/files/dir_1/x"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"data\"")), QStringLiteral("\"dir_1\""));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/files/data")), QStringLiteral("/files/dir_1"));
    }

    void testSeedPathMatchesWithoutTrailingSlash()
    {
        Anonymizer anonymizer;
        anonymizer.seedPath(QStringLiteral("/home/username/Nextcloud/data/admin/"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"/home/username/Nextcloud/data/admin\"")), QStringLiteral("\"/home/dir_1/dir_2/dir_3/dir_4\""));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/home/username/Nextcloud/data/admin/a.txt")), QStringLiteral("/home/dir_1/dir_2/dir_3/dir_4/a.txt"));
    }

    void testSeedPathDoesNotEatLongerName()
    {
        Anonymizer anonymizer;
        anonymizer.seedPath(QStringLiteral("/sync/root"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/sync/root2")), QStringLiteral("/sync/root2"));
    }

    void testSeedPathRelativeToHome()
    {
        Anonymizer anonymizer;
        anonymizer.seedPath(QStringLiteral("Nextcloud/data/admin"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("for folder [Nextcloud/data/admin] of account")),
                 QStringLiteral("for folder [dir_1/dir_2/dir_3] of account"));
    }

    void testProtectedValueKeptWhenProtectedAfterSeeding()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral(".sync-exclude.lst"), false);
        anonymizer.protect(QStringLiteral(".sync-exclude.lst"));
        const auto line = QStringLiteral("/dir/.sync-exclude.lst");
        QCOMPARE(anonymizer.anonymizeText(line), line);
        QVERIFY(!anonymizer.mapping().contains(QStringLiteral(".sync-exclude.lst")));
    }

    void testSeedPathMatchesBackslashForm()
    {
        Anonymizer anonymizer;
        anonymizer.seedPath(QStringLiteral("C:/Users/alice/Work"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("C:\\Users\\alice\\Work\\a.txt")), QStringLiteral("C:\\Users\\dir_1\\dir_2\\a.txt"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("C:/Users/alice/Work/a.txt")), QStringLiteral("C:/Users/dir_1/dir_2/a.txt"));
    }

    void testIpv4MappedIpv6AddressIsScrubbed()
    {
        Anonymizer anonymizer;
        const auto scrubbed = anonymizer.anonymizeText(QStringLiteral("peer ::ffff:192.168.1.5 done"));
        QVERIFY(!scrubbed.contains(QLatin1String("192.168.1.5")));
        QVERIFY(!scrubbed.contains(QLatin1String("168.1.5")));
    }

    void testProtectedValueWinsOverShorterSeed()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("sync"));
        anonymizer.protect(QStringLiteral(".sync-exclude.lst"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("sync uses /dir/.sync-exclude.lst")), QStringLiteral("user1 uses /dir/.sync-exclude.lst"));
    }

    void testProtectedValueWinsOverLaterShorterSeed()
    {
        Anonymizer anonymizer;
        anonymizer.protect(QStringLiteral(".sync-exclude.lst"));
        anonymizer.seedUser(QStringLiteral("sync"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("sync uses /dir/.sync-exclude.lst")), QStringLiteral("user1 uses /dir/.sync-exclude.lst"));
    }

    void testProtectedNameIsNotSeeded()
    {
        Anonymizer anonymizer;
        anonymizer.protect(QStringLiteral(".sync-exclude.lst"));
        anonymizer.seedName(QStringLiteral(".sync-exclude.lst"), false);
        const auto line = QStringLiteral("/dir/.sync-exclude.lst");
        QCOMPARE(anonymizer.anonymizeText(line), line);
        QVERIFY(!anonymizer.mapping().contains(QStringLiteral(".sync-exclude.lst")));
    }

    void testSeedNameInCommaSeparatedPathList()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("Project"), true);
        anonymizer.seedName(QStringLiteral("gIQz5PrnCr"), false);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"Project/gIQz5PrnCr, Project/x\"")), QStringLiteral("\"dir_1/file_1, dir_1/x\""));
    }

    void testSeedNameWithoutSeparatorKeepsProse()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("data"), true);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"read data\" and data, more")), QStringLiteral("\"read data\" and data, more"));
    }

    void testSeedNameReplacesPercentEncodedForm()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("My Folder"), true);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/dav/files/My%20Folder/x")), QStringLiteral("/dav/files/dir_1/x"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"My Folder\"")), QStringLiteral("\"dir_1\""));
    }

    void testSeedNameSharesTokenWithSeededPath()
    {
        Anonymizer anonymizer;
        anonymizer.seedPath(QStringLiteral("/home/other/Media"));
        anonymizer.seedName(QStringLiteral("Media"), true);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"Media\"")), QStringLiteral("\"dir_2\""));
    }

    void testSeedNameKeepsLooserRuleOfSeededUser()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("admin"));
        anonymizer.seedName(QStringLiteral("admin"), true);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("by admin done")), QStringLiteral("by user1 done"));
    }

    void testManySeededNamesDoNotLeak()
    {
        Anonymizer anonymizer;
        constexpr auto nameCount = 20000;
        for (auto nameNumber = 1; nameNumber <= nameCount; ++nameNumber) {
            anonymizer.seedName(QStringLiteral("name_%1.txt").arg(nameNumber), false);
        }

        const auto scrubbed = anonymizer.anonymizeText(QStringLiteral("\"name_1.txt\" \"name_19999.txt\" \"name_20001.txt\""));
        QCOMPARE(scrubbed, QStringLiteral("\"file_1.txt\" \"file_19999.txt\" \"name_20001.txt\""));
    }

    void testBareDoubleColonKept()
    {
        Anonymizer anonymizer;
        const auto line = QStringLiteral("state :: ready and :: again");
        QCOMPARE(anonymizer.anonymizeText(line), line);
    }

    void testSeedUserReplacesPercentEncodedForm()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("alice@example.com"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("/dav/files/alice%40example.com/x and alice@example.com")),
                 QStringLiteral("/dav/files/user1/x and user1"));
    }

    void testSeedPathMatchesQDebugEscapedBackslashes()
    {
        Anonymizer anonymizer;
        anonymizer.seedPath(QStringLiteral("C:/Users/alice/Nextcloud"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral(R"(C:\\Users\\alice\\Nextcloud\\a)")), QStringLiteral(R"(C:\\Users\\dir_1\\dir_2\\a)"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral(R"(C:\Users\alice\Nextcloud\a)")), QStringLiteral(R"(C:\Users\dir_1\dir_2\a)"));
    }

    void testSeedDoesNotBreakIpAddress()
    {
        Anonymizer shortUser;
        shortUser.seedUser(QStringLiteral("10"));
        QCOMPARE(shortUser.anonymizeText(QStringLiteral("connect 10.0.0.1 as 10")), QStringLiteral("connect 127.0.0.1 as user1"));

        Anonymizer hexadecimalUser;
        hexadecimalUser.seedUser(QStringLiteral("dead"));
        QCOMPARE(hexadecimalUser.anonymizeText(QStringLiteral("addr fe80::dead:beef user dead")), QStringLiteral("addr 127.0.0.1 user user1"));
    }

    void testSingleWordSeedNeedsWordBoundaries()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("admin"));
        anonymizer.seedUser(QStringLiteral("jo@example.com"));
        anonymizer.seedApplicationName(QStringLiteral("Cloud"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("administrator admin, /files/admin/ Clouds Cloud")),
                 QStringLiteral("administrator user1, /files/user1/ Clouds app1"));
        // An address is specific enough to match inside a longer word.
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("xjo@example.comx")), QStringLiteral("xuser2x"));
    }

    void testPseudonymNeverEqualsItsRealValue()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("user1"));
        anonymizer.seedName(QStringLiteral("file_1.txt"), false);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("user1")), QStringLiteral("user2"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("file_1.txt")), QStringLiteral("file_2.txt"));
    }

    void testProtectedValueIsNotSeeded()
    {
        Anonymizer anonymizer;
        anonymizer.protect(QStringLiteral("admin"));
        anonymizer.seedUser(QStringLiteral("admin"));
        anonymizer.seedApplicationName(QStringLiteral("admin"));
        anonymizer.seedServer(QStringLiteral("admin"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("admin")), QStringLiteral("admin"));
        QVERIFY(!anonymizer.mapping().contains(QStringLiteral("admin")));
    }

    void testIpv4BeforeTrailingPunctuationIsScrubbed()
    {
        Anonymizer anonymizer;
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("connect to 192.168.1.5. done, 10.0.0.1, (10.0.0.2) 10.0.0.3:80")),
                 QStringLiteral("connect to 127.0.0.1. done, 127.0.0.2, (127.0.0.3) 127.0.0.4:80"));
        // Five numbers are a version string, not an address.
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("version 1.2.3.4.5")), QStringLiteral("version 1.2.3.4.5"));
    }

    void testSeedNameReplacesQDebugEscapedForm()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("My \"Doc\".txt"), false);
        anonymizer.seedName(QStringLiteral("a\\b.txt"), false);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"My \\\"Doc\\\".txt\" \"a\\\\b.txt\"")), QStringLiteral("\"file_1.txt\" \"file_2.txt\""));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("My \"Doc\".txt a\\b.txt")), QStringLiteral("file_1.txt file_2.txt"));
    }

    void testJournalNameAtEndOfLogLine()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(u"Orders"_s, true);
        QCOMPARE(anonymizer.anonymizeText(u"Plans, Orders\n"_s), u"Plans, dir_1\n"_s);
        QCOMPARE(anonymizer.anonymizeText(u"Orders\r\n"_s), u"dir_1\r\n"_s);
        QCOMPARE(anonymizer.anonymizeText(u"Pending Orders\n"_s), u"Pending Orders\n"_s);
    }

    void testSeededNameInCommaSeparatedListIsReplaced()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(QStringLiteral("Travel plans"), false);
        anonymizer.seedName(QStringLiteral("Plans"), true);
        anonymizer.seedName(QStringLiteral("Orders"), true);
        anonymizer.seedName(QStringLiteral("notes.txt"), false);
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"Travel plans, notes.txt\"")), QStringLiteral("\"file_1, file_2.txt\""));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("\"Plans, Orders\"")), QStringLiteral("\"dir_1, dir_2\""));
        // Prose and longer names around a plain word are not touched.
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("Plans are late, a Plans b, Plans.doc, Plans copy")),
                 QStringLiteral("Plans are late, a Plans b, Plans.doc, Plans copy"));
    }

    void testSeededNonAsciiNameInQDebugByteArrayIsReplaced()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(u"Jörg.txt"_s, false);
        anonymizer.seedName(u"Übung"_s, true);

        QString logLine;
        QDebug(&logLine) << QByteArray("J\xC3\xB6rg.txt")
                         << QByteArray(
                                "\xC3\x9C"
                                "bung");
        QVERIFY(logLine.contains(u"\\x"_s));
        QCOMPARE(anonymizer.anonymizeText(logLine).trimmed(), u"\"file_1.txt\" \"dir_1\""_s);
    }

    void testSeededServerAddressIsReplacedAsWhole()
    {
        Anonymizer anonymizer;
        anonymizer.seedServer(QStringLiteral("https://10.0.0.5"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("host 10.0.0.5 up")), QStringLiteral("host server1.example up"));
    }

    void testProtectedValueSurvivesIpPass()
    {
        Anonymizer anonymizer;
        anonymizer.protect(QStringLiteral("3.16.3.0"));
        const auto scrubbed = anonymizer.anonymizeText(QStringLiteral("version 3.16.3.0 from 192.168.1.5"));
        QVERIFY(scrubbed.contains(QLatin1String("3.16.3.0")));
        QVERIFY(!scrubbed.contains(QLatin1String("192.168.1.5")));
        QVERIFY(scrubbed.contains(QLatin1String("127.0.0.1")));
    }

    void testSeededValuesMatchOtherCasings()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(u"Alice"_s);
        anonymizer.seedServer(u"https://Cloud.Example.com"_s);
        anonymizer.seedPath(u"C:/Users/Bob/Work"_s);
        QCOMPARE(anonymizer.anonymizeText(u"by ALICE, alice and Alice and aLiCe"_s), u"by user1, user1 and user1 and user1"_s);
        QCOMPARE(anonymizer.anonymizeText(u"CLOUD.EXAMPLE.COM"_s), u"server1.example"_s);
        QCOMPARE(anonymizer.anonymizeText(uR"(c:\Users\bob\Work\a.txt)"_s), uR"(C:\Users\dir_1\dir_2\a.txt)"_s);
        QCOMPARE(anonymizer.anonymizeText(uR"(C:\USERS\Bob\WORK\a.txt)"_s), uR"(C:\Users\dir_1\dir_2\a.txt)"_s);
    }

    void testSeededNamesAreMatchedIgnoringCase()
    {
        Anonymizer anonymizer;
        anonymizer.seedName(u"Data.txt"_s, false);
        QCOMPARE(anonymizer.anonymizeText(u"\"Data.txt\" \"data.txt\""_s), u"\"file_1.txt\" \"file_1.txt\""_s);
    }

    void testReadableDomainsIncludeSubdomains()
    {
        Anonymizer anonymizer;
        QCOMPARE(anonymizer.anonymizeText(u"https://apps.nextcloud.com/x https://notnextcloud.com/x"_s),
                 u"https://apps.nextcloud.com/x https://server1.example/x"_s);
    }

    void testEmailAddressesAreReplaced()
    {
        Anonymizer anonymizer;
        QCOMPARE(anonymizer.anonymizeText(u"mail bob@corp.example.org and bob@corp.example.org, carol@other.net"_s),
                 u"mail email1@example.invalid and email1@example.invalid, email2@example.invalid"_s);
        // The scale suffix of an image is not an address.
        QCOMPARE(anonymizer.anonymizeText(u"icon@2x.png"_s), u"icon@2x.png"_s);
    }

    void testEmailAtSeededServer()
    {
        Anonymizer anonymizer;
        anonymizer.seedServer(u"https://corp.example.org"_s);
        const auto result = anonymizer.anonymizeText(u"bob@corp.example.org https://corp.example.org"_s);
        QCOMPARE(result, u"email1@example.invalid https://server1.example"_s);
        QCOMPARE(anonymizer.anonymizeText(result), result);
    }

    void testSeededUserAddressIsNotReplacedTwice()
    {
        Anonymizer anonymizer;
        anonymizer.seedUser(u"alice@corp.example.org"_s);
        QCOMPARE(anonymizer.anonymizeText(u"from alice@corp.example.org"_s), u"from user1"_s);
        QCOMPARE(anonymizer.mapping().size(), 1);
    }

    void testUrlHostsAreReplacedExceptReadableOnes()
    {
        Anonymizer anonymizer;
        QCOMPARE(
            anonymizer.anonymizeText(u"GET https://cloud.corp.org/status.php, https://github.com/nextcloud, wss://cloud.corp.org:443/x, http://10.0.0.5/"_s),
            u"GET https://server1.example/status.php, https://github.com/nextcloud, wss://server1.example:443/x, http://127.0.0.1/"_s);
    }
};

QTEST_GUILESS_MAIN(TestAnonymizer)
#include "testanonymizer.moc"
