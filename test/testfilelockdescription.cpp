/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "filelockdescription.h"

#include "common/syncitemenums.h"

#include <QTest>

Q_DECLARE_METATYPE(OCC::SyncJournalFileLockInfo)

using namespace OCC;
using namespace Qt::StringLiterals;
using LockOwnerType = SyncFileItemEnums::LockOwnerType;

namespace
{

constexpr auto currentUserId = "frank";
constexpr auto otherUserId = "anna";
constexpr auto lockToken = "opaquelocktoken:1234";
constexpr auto unknownLockOwnerType = 7;
constexpr auto halfAnHourInSeconds = 30 * 60;

const QDateTime lockTime(QDate(2026, 12, 3), QTime(10, 42));
const QDateTime now(QDate(2026, 12, 3), QTime(10, 50));

SyncJournalFileLockInfo lockInfo(const LockOwnerType type, const QString &ownerId, const QString &displayName, const QDateTime &time = lockTime)
{
    SyncJournalFileLockInfo info;
    info._locked = true;
    info._lockOwnerType = static_cast<qint64>(type);
    info._lockOwnerId = ownerId;
    info._lockOwnerDisplayName = displayName;
    info._lockTime = time.isValid() ? time.toSecsSinceEpoch() : 0;
    return info;
}

QString shortTime(const QDateTime &time)
{
    return QLocale::c().toString(time.time(), QLocale::ShortFormat);
}

}

class TestFileLockDescription : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testIsLockedByOthers_data()
    {
        QTest::addColumn<bool>("locked");
        QTest::addColumn<qint64>("lockOwnerType");
        QTest::addColumn<QString>("lockOwnerId");
        QTest::addColumn<QString>("lockToken");
        QTest::addColumn<bool>("expected");

        const auto user = static_cast<qint64>(LockOwnerType::UserLock);
        const auto app = static_cast<qint64>(LockOwnerType::AppLock);
        const auto token = static_cast<qint64>(LockOwnerType::TokenLock);

        QTest::newRow("not locked") << false << user << QString::fromLatin1(otherUserId) << QString() << false;
        QTest::newRow("own user lock") << true << user << QString::fromLatin1(currentUserId) << QString() << false;
        QTest::newRow("user lock by someone else") << true << user << QString::fromLatin1(otherUserId) << QString() << true;
        QTest::newRow("own token lock with known token") << true << token << QString::fromLatin1(currentUserId) << QString::fromLatin1(lockToken) << false;
        QTest::newRow("own token lock from another device") << true << token << QString::fromLatin1(currentUserId) << QString() << true;
        QTest::newRow("token lock by someone else") << true << token << QString::fromLatin1(otherUserId) << QString::fromLatin1(lockToken) << true;
        QTest::newRow("app lock") << true << app << QString() << QString() << true;
        QTest::newRow("unknown lock type") << true << static_cast<qint64>(unknownLockOwnerType) << QString::fromLatin1(currentUserId) << QString() << true;
    }

    void testIsLockedByOthers()
    {
        QFETCH(bool, locked);
        QFETCH(qint64, lockOwnerType);
        QFETCH(QString, lockOwnerId);
        QFETCH(QString, lockToken);
        QFETCH(bool, expected);

        SyncJournalFileLockInfo info;
        info._locked = locked;
        info._lockOwnerType = lockOwnerType;
        info._lockOwnerId = lockOwnerId;
        info._lockToken = lockToken;

        QCOMPARE(FileLockDescription::isLockedByOthers(info, QString::fromLatin1(currentUserId)), expected);
    }

    void testOwnerText_notLocked()
    {
        auto info = lockInfo(LockOwnerType::UserLock, QString::fromLatin1(otherUserId), u"Anna"_s);
        info._locked = false;
        QVERIFY(FileLockDescription::ownerText(info, QString::fromLatin1(currentUserId), now, QLocale::c()).isEmpty());
    }

    void testOwnerText_data()
    {
        QTest::addColumn<SyncJournalFileLockInfo>("info");
        QTest::addColumn<QString>("expected");

        const auto since = shortTime(lockTime);

        auto ownUserLock = lockInfo(LockOwnerType::UserLock, QString::fromLatin1(currentUserId), u"Frank"_s);
        QTest::newRow("own user lock") << ownUserLock << u"Locked by you since %1"_s.arg(since);

        auto ownTokenLock = lockInfo(LockOwnerType::TokenLock, QString::fromLatin1(currentUserId), u"Frank (Desktop client)"_s);
        ownTokenLock._lockToken = QString::fromLatin1(lockToken);
        QTest::newRow("own token lock") << ownTokenLock << u"Locked by you since %1"_s.arg(since);

        QTest::newRow("own lock without lock time") << lockInfo(LockOwnerType::UserLock, QString::fromLatin1(currentUserId), u"Frank"_s, {})
                                                    << u"Locked by you"_s;

        QTest::newRow("user lock by someone else") << lockInfo(LockOwnerType::UserLock, QString::fromLatin1(otherUserId), u"Anna"_s)
                                                   << u"Locked by Anna since %1"_s.arg(since);
        QTest::newRow("user lock without display name")
            << lockInfo(LockOwnerType::UserLock, QString::fromLatin1(otherUserId), {}) << u"Locked by anna since %1"_s.arg(since);
        QTest::newRow("user lock without lock time") << lockInfo(LockOwnerType::UserLock, QString::fromLatin1(otherUserId), u"Anna"_s, {})
                                                     << u"Locked by Anna"_s;

        QTest::newRow("token lock by someone else") << lockInfo(LockOwnerType::TokenLock, QString::fromLatin1(otherUserId), u"Anna (Desktop client)"_s)
                                                    << u"Anna (Desktop client) is editing this file since %1"_s.arg(since);
        QTest::newRow("own token lock from another device") << lockInfo(LockOwnerType::TokenLock, QString::fromLatin1(currentUserId), u"Frank (iOS client)"_s)
                                                            << u"Frank (iOS client) is editing this file since %1"_s.arg(since);
        QTest::newRow("token lock without lock time") << lockInfo(LockOwnerType::TokenLock, QString::fromLatin1(otherUserId), u"Anna (Desktop client)"_s, {})
                                                      << u"Anna (Desktop client) is editing this file"_s;

        QTest::newRow("app lock") << lockInfo(LockOwnerType::AppLock, {}, u"Nextcloud Office"_s) << u"Being edited in Nextcloud Office since %1"_s.arg(since);
        auto appLockWithoutName = lockInfo(LockOwnerType::AppLock, {}, {});
        appLockWithoutName._lockEditorApp = u"richdocuments"_s;
        QTest::newRow("app lock without display name") << appLockWithoutName << u"Being edited in richdocuments since %1"_s.arg(since);
        QTest::newRow("app lock without lock time") << lockInfo(LockOwnerType::AppLock, {}, u"Text"_s, {}) << u"Being edited in Text"_s;

        QTest::newRow("unnamed lock") << lockInfo(LockOwnerType::AppLock, {}, {}) << u"Locked since %1"_s.arg(since);
        QTest::newRow("unnamed lock without lock time") << lockInfo(LockOwnerType::UserLock, {}, {}, {}) << u"Locked"_s;

        const auto yesterday = lockTime.addDays(-1);
        QTest::newRow("lock taken on another day") << lockInfo(LockOwnerType::UserLock, QString::fromLatin1(otherUserId), u"Anna"_s, yesterday)
                                                   << u"Locked by Anna since %1"_s.arg(QLocale::c().toString(yesterday, QLocale::ShortFormat));
    }

    void testOwnerText()
    {
        QFETCH(SyncJournalFileLockInfo, info);
        QFETCH(QString, expected);

        QCOMPARE(FileLockDescription::ownerText(info, QString::fromLatin1(currentUserId), now, QLocale::c()), expected);
    }

    void testExpiryText_data()
    {
        QTest::addColumn<bool>("locked");
        QTest::addColumn<qint64>("lockTimeout");
        QTest::addColumn<QDateTime>("currentTime");
        QTest::addColumn<QString>("expected");

        const auto expiry = lockTime.addSecs(halfAnHourInSeconds);

        QTest::newRow("expires later today") << true << qint64{halfAnHourInSeconds} << now << u"Lock expires at %1"_s.arg(shortTime(expiry));
        QTest::newRow("expires on another day") << true << qint64{halfAnHourInSeconds} << lockTime.addSecs(-halfAnHourInSeconds).addDays(-1)
                                                << u"Lock expires at %1"_s.arg(QLocale::c().toString(expiry, QLocale::ShortFormat));
        QTest::newRow("not locked") << false << qint64{halfAnHourInSeconds} << now << QString();
        QTest::newRow("never expires") << true << qint64{0} << now << QString();
        QTest::newRow("negative timeout") << true << qint64{-1} << now << QString();
        QTest::newRow("expires right now") << true << qint64{halfAnHourInSeconds} << expiry << QString();
        QTest::newRow("already expired") << true << qint64{halfAnHourInSeconds} << expiry.addSecs(1) << QString();
    }

    void testExpiryText()
    {
        QFETCH(bool, locked);
        QFETCH(qint64, lockTimeout);
        QFETCH(QDateTime, currentTime);
        QFETCH(QString, expected);

        auto info = lockInfo(LockOwnerType::UserLock, QString::fromLatin1(otherUserId), u"Anna"_s);
        info._locked = locked;
        info._lockTimeout = lockTimeout;

        QCOMPARE(FileLockDescription::expiryText(info, currentTime, QLocale::c()), expected);
    }

    void testFormatTime()
    {
        const auto locale = QLocale::c();
        QCOMPARE(FileLockDescription::formatTime(lockTime, now, locale), shortTime(lockTime));

        const auto endOfDay = QDateTime(now.date(), QTime(23, 59));
        QCOMPARE(FileLockDescription::formatTime(endOfDay, now, locale), shortTime(endOfDay));

        const auto previousDay = QDateTime(now.date().addDays(-1), QTime(23, 59));
        const auto previousDayText = FileLockDescription::formatTime(previousDay, now, locale);
        QCOMPARE(previousDayText, locale.toString(previousDay, QLocale::ShortFormat));
        QVERIFY(previousDayText.contains(shortTime(previousDay)));
        QVERIFY(previousDayText != shortTime(previousDay));
    }
};

QTEST_GUILESS_MAIN(TestFileLockDescription)
#include "testfilelockdescription.moc"
