/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "accountmanager.h"
#include "configfile.h"
#include "macOS/pendingattachment.h"
#include "macOS/usernotificationimage.h"
#include "syncenginetestutils.h"

#include <QBuffer>
#include <QDir>
#include <QPointer>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

using namespace OCC;
using namespace OCC::Mac;
using namespace Qt::StringLiterals;
using namespace std::chrono_literals;

namespace
{

constexpr auto shortTimeout = 50ms;
constexpr auto longTimeout = 10s;
constexpr auto testImageSize = 64;
constexpr auto avatarPath = "/remote.php/dav/avatars/bob/512.png"_L1;

QImage makeTestImage(const QColor &color)
{
    QImage image(testImageSize, testImageSize, QImage::Format_ARGB32);
    image.fill(color);
    return image;
}

QByteArray pngData(const QImage &image)
{
    QByteArray data;
    QBuffer buffer(&data);
    buffer.open(QIODevice::WriteOnly);
    image.save(&buffer, "PNG");
    return data;
}

QStringList filesIn(const QString &directory)
{
    return QDir(directory).entryList(QDir::Files);
}

/// Records the completion of a PendingAttachment.
struct CompletionRecorder {
    int calls = 0;
    QString attachmentPath;

    UserNotification::PendingAttachment::Completion completion()
    {
        return [this](const QString &path) {
            ++calls;
            attachmentPath = path;
        };
    }
};

} // anonymous namespace

class TestMacUserNotificationImage : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    AccountState *_accountState = nullptr;
    QList<QUrl> _requestedUrls;
    std::function<QNetworkReply *(QNetworkAccessManager::Operation, const QNetworkRequest &, QObject *)> _replyFactory;

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());

        auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example.com"_s));
        account->setDavUser(u"alice"_s);
        account->setServerVersion(u"30.0.0"_s);
        const auto network = new FakeQNAM({});
        network->setOverride([this, network](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            _requestedUrls.append(request.url());
            return _replyFactory(operation, request, network);
        });
        account->setCredentials(new FakeCredentials(network));
        _accountState = AccountManager::instance()->addAccount(account);
        QVERIFY(_accountState);
    }

    void cleanupTestCase()
    {
        AccountManager::instance()->removeAccountState(_accountState);
        _accountState = nullptr;
    }

    void init()
    {
        _requestedUrls.clear();
        _replyFactory = [](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QObject *parent) {
            return new FakeErrorReply(operation, request, parent, 404);
        };
    }

    void writeAttachmentImageWritesPng()
    {
        QTemporaryDir directory;
        const auto path = UserNotification::writeAttachmentImage(makeTestImage(Qt::red), directory.path());

        QVERIFY(path.startsWith(directory.path()));
        QVERIFY(path.endsWith(u".png"_s));
        const QImage written(path, "PNG");
        QCOMPARE(written.size(), QSize(testImageSize, testImageSize));
        QCOMPARE(written.pixelColor(0, 0), QColor(Qt::red));
    }

    void writeAttachmentImageCreatesDirectoryWithUniqueFiles()
    {
        QTemporaryDir parent;
        const auto directory = parent.filePath(u"notification-attachments"_s);

        const auto first = UserNotification::writeAttachmentImage(makeTestImage(Qt::red), directory);
        const auto second = UserNotification::writeAttachmentImage(makeTestImage(Qt::blue), directory);

        QVERIFY(!first.isEmpty());
        QVERIFY(!second.isEmpty());
        QVERIFY(first != second);
        QCOMPARE(filesIn(directory).size(), 2);
    }

    void writeAttachmentImageRejectsNullImage()
    {
        QTemporaryDir directory;
        QVERIFY(UserNotification::writeAttachmentImage({}, directory.path()).isEmpty());
        QVERIFY(filesIn(directory.path()).isEmpty());
    }

    void writeAttachmentImageFailsForUnusableDirectory()
    {
        QTemporaryDir parent;
        const auto blockingFile = parent.filePath(u"not-a-directory"_s);
        QFile file(blockingFile);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.close();

        QVERIFY(UserNotification::writeAttachmentImage(makeTestImage(Qt::red), blockingFile + u"/attachments"_s).isEmpty());
    }

    void pendingAttachmentDeliversFileInTime()
    {
        QTemporaryDir directory;
        CompletionRecorder recorder;
        const QPointer pending = new UserNotification::PendingAttachment(shortTimeout, recorder.completion());
        const auto path = UserNotification::writeAttachmentImage(makeTestImage(Qt::red), directory.path());

        pending->setAttachmentFile(path);

        QCOMPARE(recorder.calls, 1);
        QCOMPARE(recorder.attachmentPath, path);
        QTRY_VERIFY(pending.isNull());
        QCOMPARE(recorder.calls, 1);
        QVERIFY(QFile::exists(path));
    }

    void pendingAttachmentWithoutPictureCompletesAtOnce()
    {
        CompletionRecorder recorder;
        const QPointer pending = new UserNotification::PendingAttachment(longTimeout, recorder.completion());

        pending->setAttachmentFile({});

        QCOMPARE(recorder.calls, 1);
        QVERIFY(recorder.attachmentPath.isEmpty());
        QTRY_VERIFY(pending.isNull());
    }

    void pendingAttachmentTimesOutAndRemovesLateFile()
    {
        QTemporaryDir directory;
        const auto lateFile = UserNotification::writeAttachmentImage(makeTestImage(Qt::red), directory.path());
        QVERIFY(!lateFile.isEmpty());

        int calls = 0;
        QString attachmentPath;
        QPointer<UserNotification::PendingAttachment> pending;
        pending = new UserNotification::PendingAttachment(shortTimeout, [&](const QString &path) {
            ++calls;
            attachmentPath = path;
            pending->setAttachmentFile(lateFile);
        });

        QTRY_COMPARE(calls, 1);
        QVERIFY(attachmentPath.isEmpty());
        QVERIFY(!QFile::exists(lateFile));
        QTRY_VERIFY(pending.isNull());
    }

    void requestFileThumbnailWritesPreview()
    {
        QTemporaryDir directory;
        const auto source = directory.filePath(u"source.png"_s);
        QVERIFY(makeTestImage(Qt::red).save(source));

        CompletionRecorder recorder;
        const auto pending = new UserNotification::PendingAttachment(longTimeout, recorder.completion());
        UserNotification::requestFileThumbnail(source, directory.path(), pending);

        QTRY_COMPARE(recorder.calls, 1);
        QVERIFY(recorder.attachmentPath != source);
        const QImage thumbnail(recorder.attachmentPath, "PNG");
        QVERIFY(!thumbnail.isNull());
        QCOMPARE(thumbnail.pixelColor(thumbnail.rect().center()), QColor(Qt::red));
    }

    void requestFileThumbnailForMissingFile()
    {
        QTemporaryDir directory;
        QVERIFY(directory.isValid());
        CompletionRecorder recorder;
        const auto pending = new UserNotification::PendingAttachment(longTimeout, recorder.completion());
        UserNotification::requestFileThumbnail(directory.filePath(u"missing.png"_s), directory.path(), pending);

        QTRY_COMPARE(recorder.calls, 1);
        QVERIFY(recorder.attachmentPath.isEmpty());
        QVERIFY(filesIn(directory.path()).isEmpty());
    }

    void requestSenderAvatarWritesCircularAvatar()
    {
        _replyFactory = [](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QObject *parent) {
            return new FakePayloadReply(operation, request, pngData(makeTestImage(Qt::blue)), parent);
        };
        QTemporaryDir directory;
        CompletionRecorder recorder;
        const auto pending = new UserNotification::PendingAttachment(longTimeout, recorder.completion());

        UserNotification::requestSenderAvatar(_accountState->account()->id(), u"bob"_s, directory.path(), pending);

        QTRY_COMPARE(recorder.calls, 1);
        QCOMPARE(_requestedUrls.size(), 1);
        QCOMPARE(_requestedUrls.constFirst().path(), avatarPath);
        const QImage avatar(recorder.attachmentPath, "PNG");
        QCOMPARE(avatar.size(), QSize(testImageSize, testImageSize));
        QCOMPARE(avatar.pixelColor(testImageSize / 2, testImageSize / 2), QColor(Qt::blue));
        QCOMPARE(avatar.pixelColor(0, 0).alpha(), 0);
    }

    void requestSenderAvatarWithoutServerAvatar()
    {
        QTemporaryDir directory;
        CompletionRecorder recorder;
        const auto pending = new UserNotification::PendingAttachment(longTimeout, recorder.completion());

        UserNotification::requestSenderAvatar(_accountState->account()->id(), u"bob"_s, directory.path(), pending);

        QTRY_COMPARE(recorder.calls, 1);
        QVERIFY(recorder.attachmentPath.isEmpty());
        QCOMPARE(_requestedUrls.size(), 1);
        QVERIFY(filesIn(directory.path()).isEmpty());
    }

    void requestSenderAvatarForUnknownAccount()
    {
        QTemporaryDir directory;
        CompletionRecorder recorder;
        const auto pending = new UserNotification::PendingAttachment(longTimeout, recorder.completion());

        UserNotification::requestSenderAvatar(u"unknown-account"_s, u"bob"_s, directory.path(), pending);

        QCOMPARE(recorder.calls, 1);
        QVERIFY(recorder.attachmentPath.isEmpty());
        QVERIFY(_requestedUrls.isEmpty());
    }

    void requestSenderAvatarTimesOut()
    {
        QPointer<QNetworkReply> reply;
        _replyFactory = [&reply](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QObject *parent) {
            const auto hangingReply = new FakeHangingReply(operation, request, parent);
            reply = hangingReply;
            return hangingReply;
        };
        QTemporaryDir directory;
        CompletionRecorder recorder;
        const QPointer pending = new UserNotification::PendingAttachment(shortTimeout, recorder.completion());

        UserNotification::requestSenderAvatar(_accountState->account()->id(), u"bob"_s, directory.path(), pending);

        QCOMPARE(_requestedUrls.size(), 1);
        QCOMPARE(_requestedUrls.constFirst().path(), avatarPath);
        QVERIFY(reply);
        QVERIFY(!reply->isFinished());
        QTRY_COMPARE(recorder.calls, 1);
        QVERIFY(recorder.attachmentPath.isEmpty());
        QTRY_VERIFY(pending.isNull());
        QTRY_VERIFY(reply.isNull());
        QVERIFY(filesIn(directory.path()).isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestMacUserNotificationImage)
#include "testmacusernotificationimage.moc"
