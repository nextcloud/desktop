/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include "account.h"
#include "accountmanager.h"
#include "accountstate.h"
#include "boundedthumbnailjob.h"
#include "common/shellextensionutils.h"
#include "common/vfs.h"
#include "config.h"
#include "configfile.h"
#include "folderman.h"
#include "libsync/vfs/cfapi/shellext/configvfscfapishellext.h"
#include "ocssharejob.h"
#include "shellextensionsserver.h"
#include "syncengine.h"
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "vfs/cfapi/shellext/customstateprovideripc.h"
#include "vfs/cfapi/shellext/ipccommon.h"
#include "vfs/cfapi/shellext/thumbnailprovider.h"
#include "vfs/cfapi/shellext/thumbnailprovideripc.h"

#include <QElapsedTimer>
#include <QImage>
#include <QJsonDocument>
#include <QJsonParseError>
#include <QLocalSocket>
#include <QPainter>
#include <QScopeGuard>
#include <QTemporaryDir>
#include <QTimer>
#include <QtTest>
#include <atomic>
#include <cstring>
#include <thread>
#include <vector>

long dllObjectsCount = 0;

using namespace Qt::StringLiterals;

namespace
{
static constexpr auto roootFolderName = "A";
static constexpr auto imagesFolderName = "photos";
static constexpr auto filesFolderName = "files";
static constexpr auto shellExtensionServerOverrideIntervalMs = 1000LL * 2LL;

class FakeShellItem : public IShellItem
{
public:
    FakeShellItem(QString filePath, SFGAOF attributes)
        : _filePath(std::move(filePath))
        , _attributes(attributes)
    {
    }

    IFACEMETHODIMP QueryInterface(REFIID riid, void **ppv) override
    {
        if (!ppv) {
            return E_POINTER;
        }
        *ppv = nullptr;
        if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IShellItem)) {
            *ppv = static_cast<IShellItem *>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    IFACEMETHODIMP_(ULONG) AddRef() override
    {
        return InterlockedIncrement(&_refCount);
    }

    IFACEMETHODIMP_(ULONG) Release() override
    {
        const auto count = InterlockedDecrement(&_refCount);
        if (count == 0) {
            delete this;
        }
        return count;
    }

    IFACEMETHODIMP BindToHandler(IBindCtx *, REFGUID, REFIID, void **ppv) override
    {
        if (ppv) {
            *ppv = nullptr;
        }
        return E_NOTIMPL;
    }

    IFACEMETHODIMP GetParent(IShellItem **ppsi) override
    {
        if (ppsi) {
            *ppsi = nullptr;
        }
        return E_NOTIMPL;
    }

    IFACEMETHODIMP GetDisplayName(SIGDN sigdnName, LPWSTR *ppszName) override
    {
        if (!ppszName) {
            return E_POINTER;
        }
        *ppszName = nullptr;
        if (sigdnName != SIGDN_FILESYSPATH) {
            return E_INVALIDARG;
        }
        const auto wide = _filePath.toStdWString();
        const auto byteCount = (wide.size() + 1) * sizeof(wchar_t);
        auto *const copy = static_cast<wchar_t *>(::CoTaskMemAlloc(byteCount));
        if (!copy) {
            return E_OUTOFMEMORY;
        }
        std::memcpy(copy, wide.c_str(), byteCount);
        *ppszName = copy;
        return S_OK;
    }

    IFACEMETHODIMP GetAttributes(SFGAOF sfgaoMask, SFGAOF *psfgaoAttribs) override
    {
        if (!psfgaoAttribs) {
            return E_POINTER;
        }
        *psfgaoAttribs = _attributes & sfgaoMask;
        return (*psfgaoAttribs == sfgaoMask) ? S_OK : S_FALSE;
    }

    IFACEMETHODIMP Compare(IShellItem *, SICHINTF, int *piOrder) override
    {
        if (piOrder) {
            *piOrder = 0;
        }
        return E_NOTIMPL;
    }

private:
    long _refCount = 1;
    QString _filePath;
    SFGAOF _attributes = 0;
};

class ManualXmlReply : public FakeReply
{
    Q_OBJECT
public:
    ManualXmlReply(QNetworkAccessManager::Operation op, const QNetworkRequest &request, QObject *parent = nullptr)
        : FakeReply(parent)
    {
        setRequest(request);
        setUrl(request.url());
        setOperation(op);
        open(QIODevice::ReadOnly);
    }

    void completeWithXml(QByteArray xml, int httpStatus = 207)
    {
        if (_finished) {
            return;
        }
        _finished = true;
        _payload = std::move(xml);
        setHeader(QNetworkRequest::ContentTypeHeader, "application/xml; charset=utf-8"_ba);
        setAttribute(QNetworkRequest::HttpStatusCodeAttribute, httpStatus);
        setFinished(true);
        Q_EMIT readyRead();
        Q_EMIT finished();
    }

    void abort() override
    {
        if (_finished) {
            return;
        }
        _finished = true;
        setError(QNetworkReply::OperationCanceledError, "Aborted"_L1);
        setFinished(true);
        Q_EMIT errorOccurred(QNetworkReply::OperationCanceledError);
        Q_EMIT finished();
    }

    qint64 bytesAvailable() const override
    {
        return _payload.size() - _offset + QIODevice::bytesAvailable();
    }

protected:
    qint64 readData(char *data, qint64 maxSize) override
    {
        const auto remaining = _payload.size() - _offset;
        if (remaining <= 0) {
            return 0;
        }
        const auto toRead = qMin(maxSize, remaining);
        std::memcpy(data, _payload.constData() + _offset, static_cast<size_t>(toRead));
        _offset += toRead;
        return toRead;
    }

private:
    QByteArray _payload;
    qint64 _offset = 0;
    bool _finished = false;
};

class RedirectingPartialReply : public FakeReply
{
    Q_OBJECT
public:
    RedirectingPartialReply(QNetworkAccessManager::Operation op,
                            const QNetworkRequest &request,
                            QByteArray partialBytes,
                            QUrl targetUrl,
                            QObject *parent = nullptr)
        : FakeReply(parent)
        , _payload(std::move(partialBytes))
    {
        setRequest(request);
        setUrl(request.url());
        setOperation(op);
        open(QIODevice::ReadOnly);
        setAttribute(QNetworkRequest::HttpStatusCodeAttribute, 302);
        setAttribute(QNetworkRequest::RedirectionTargetAttribute, std::move(targetUrl));
        QTimer::singleShot(0, this, [this]() {
            setFinished(true);
            Q_EMIT readyRead();
            Q_EMIT finished();
        });
    }

    void abort() override
    {
        setError(QNetworkReply::OperationCanceledError, "Aborted"_L1);
        setFinished(true);
        Q_EMIT errorOccurred(QNetworkReply::OperationCanceledError);
        Q_EMIT finished();
    }

    qint64 bytesAvailable() const override
    {
        return _payload.size() - _offset + QIODevice::bytesAvailable();
    }

protected:
    qint64 readData(char *data, qint64 maxSize) override
    {
        const auto remaining = _payload.size() - _offset;
        if (remaining <= 0) {
            return 0;
        }
        const auto toRead = qMin(maxSize, remaining);
        std::memcpy(data, _payload.constData() + _offset, static_cast<size_t>(toRead));
        _offset += toRead;
        return toRead;
    }

private:
    QByteArray _payload;
    qint64 _offset = 0;
};

class DelayedPreviewReply : public FakeReply
{
    Q_OBJECT
public:
    DelayedPreviewReply(QNetworkAccessManager::Operation op,
                        const QNetworkRequest &request,
                        QByteArray payload,
                        int delayMs,
                        std::function<void()> onDone,
                        std::function<void()> onAbort,
                        QObject *parent = nullptr)
        : FakeReply(parent)
        , _payload(std::move(payload))
        , _onDone(std::move(onDone))
        , _onAbort(std::move(onAbort))
    {
        setRequest(request);
        setUrl(request.url());
        setOperation(op);
        open(QIODevice::ReadOnly);
        setHeader(QNetworkRequest::ContentTypeHeader, "image/png"_ba);
        setAttribute(QNetworkRequest::HttpStatusCodeAttribute, 200);

        _timer.setSingleShot(true);
        connect(&_timer, &QTimer::timeout, this, [this]() {
            if (_finished) {
                return;
            }
            _finished = true;
            if (_onDone) {
                _onDone();
            }
            setFinished(true);
            Q_EMIT readyRead();
            Q_EMIT finished();
        });
        _timer.start(delayMs);
    }

    void abort() override
    {
        if (_finished) {
            return;
        }
        _finished = true;
        _timer.stop();
        if (_onAbort) {
            _onAbort();
        }
        setError(QNetworkReply::OperationCanceledError, "Aborted"_L1);
        setFinished(true);
        Q_EMIT errorOccurred(QNetworkReply::OperationCanceledError);
        Q_EMIT finished();
    }

    qint64 bytesAvailable() const override
    {
        return _payload.size() - _offset + QIODevice::bytesAvailable();
    }

protected:
    qint64 readData(char *data, qint64 maxSize) override
    {
        const auto remaining = _payload.size() - _offset;
        if (remaining <= 0) {
            return 0;
        }
        const auto toRead = qMin(maxSize, remaining);
        memcpy(data, _payload.constData() + _offset, static_cast<size_t>(toRead));
        _offset += toRead;
        return toRead;
    }

private:
    QByteArray _payload;
    qint64 _offset = 0;
    QTimer _timer;
    bool _finished = false;
    std::function<void()> _onDone;
    std::function<void()> _onAbort;
};

QByteArray makeLargeNonTrivialPng(int width, int height)
{
    auto image = QImage{width, height, QImage::Format_ARGB32};
    for (auto y = 0; y < height; ++y) {
        auto *const line = reinterpret_cast<QRgb *>(image.scanLine(y));
        for (auto x = 0; x < width; ++x) {
            // High-entropy deterministic pattern so PNG output comfortably exceeds 64 KB named-pipe chunks.
            const auto hash = static_cast<quint32>((x * 73856093u) ^ (y * 19349663u) ^ ((x + y) * 83492791u));
            line[x] = qRgba(static_cast<int>(hash & 0xFFu), static_cast<int>((hash >> 8) & 0xFFu), static_cast<int>((hash >> 16) & 0xFFu), 255);
        }
    }
    auto bytes = QByteArray{};
    auto buffer = QBuffer{&bytes};
    buffer.open(QIODevice::WriteOnly);
    image.save(&buffer, "PNG");
    return bytes;
}
}

using namespace OCC;

class TestCfApiShellExtensionsIPC : public QObject
{
    Q_OBJECT

    FakeFolder fakeFolder{FileInfo()};

    QScopedPointer<FakeQNAM> fakeQnam;
    OCC::AccountPtr account;
    OCC::AccountState *accountState = nullptr;

    QScopedPointer<ShellExtensionsServer> _shellExtensionsServer;

    const QStringList dummmyImageNames = {
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(imagesFolderName) + QLatin1Char('/') + QStringLiteral("imageJpg.jpg"))},
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(imagesFolderName) + QLatin1Char('/') + QStringLiteral("imagePng.png"))},
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(imagesFolderName) + QLatin1Char('/') + QStringLiteral("imagePng.bmp"))}};
    QMap<QString, QByteArray> dummyImages;

    QString currentImage;
    QStringList requestedPreviewFileIds;
    QMap<QString, QByteArray> previewPayloadByFileId;
    int previewDelayMs = 0;
    int activePreviewCount = 0;
    int peakPreviewCount = 0;
    int abortedPreviewCount = 0;
    bool manualPropfindMode = false;
    QStringList requestedPropfindPaths;
    QList<QPointer<ManualXmlReply>> manualPropfindReplies;

    struct FileStates {
        bool _isShared = false;
        bool _isLocked = false;
    };

    const QMap<QString, FileStates> dummyFileStates = {
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(filesFolderName) + QLatin1Char('/') + QStringLiteral("test_locked_file.txt")),
         {false, true}},
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(filesFolderName) + QLatin1Char('/') + QStringLiteral("test_shared_file.txt")),
         {true, false}},
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(filesFolderName) + QLatin1Char('/') + QStringLiteral("test_shared_and_locked_file.txt")),
         {true, true}},
        {QString(QString(roootFolderName) + QLatin1Char('/') + QString(filesFolderName) + QLatin1Char('/')
                 + QStringLiteral("test_non_shared_and_non_locked_file.txt")),
         {false, false}}};

public:
    static bool replyWithNoShares;

Q_SIGNALS:
    void propfindRequested();

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);

        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());

        VfsShellExtensions::ThumbnailProviderIpc::overrideServerName = VfsShellExtensions::serverNameForApplicationNameDefault();
        VfsShellExtensions::CustomStateProviderIpc::overrideServerName = VfsShellExtensions::serverNameForApplicationNameDefault();

        _shellExtensionsServer.reset(new ShellExtensionsServer);
        _shellExtensionsServer->setIsSharedInvalidationInterval(shellExtensionServerOverrideIntervalMs);

        for (const auto &dummyImageName : dummmyImageNames) {
            const auto extension = dummyImageName.split(".").last();
            const auto format = dummyImageName.endsWith("PNG", Qt::CaseInsensitive) ? QImage::Format_ARGB32 : QImage::Format_RGB32;
            QImage image(QSize(640, 480), format);
            QPainter painter(&image);
            painter.setBrush(QBrush(Qt::red));
            painter.fillRect(QRectF(0, 0, 640, 480), Qt::red);
            QByteArray byteArray;
            QBuffer buffer(&byteArray);
            buffer.open(QIODevice::WriteOnly);
            image.save(&buffer, extension.toStdString().c_str());
            dummyImages.insert(dummyImageName, byteArray);
        }

        fakeFolder.remoteModifier().mkdir(roootFolderName);

        fakeFolder.remoteModifier().mkdir(QString(roootFolderName) + QLatin1Char('/') + QString(filesFolderName));

        fakeFolder.remoteModifier().mkdir(QString(roootFolderName) + QLatin1Char('/') + QString(imagesFolderName));

        for (const auto &fileStateKey : dummyFileStates.keys()) {
            fakeFolder.remoteModifier().insert(fileStateKey, 256);
        }

        fakeQnam.reset(new FakeQNAM({}));
        account = OCC::Account::create();
        account->setCredentials(new FakeCredentials{fakeQnam.data()});
        account->setUrl(QUrl(("http://example.de")));

        accountState = new OCC::AccountState(account);

        OCC::AccountManager::instance()->addAccount(account);

        FolderMan *folderman = FolderMan::instance();
        QVERIFY(folderman);
        QVERIFY(folderman->addFolder(accountState, folderDefinition(fakeFolder.localPath())));

        fakeQnam->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *device) {
            Q_UNUSED(device);
            QNetworkReply *reply = nullptr;

            const auto path = req.url().path();

            const auto customOperation = req.attribute(QNetworkRequest::CustomVerbAttribute).toString();

            if (customOperation == "PROPFIND"_L1) {
                Q_EMIT propfindRequested();
                requestedPropfindPaths.append(path);
                if (manualPropfindMode) {
                    auto *const manualReply = new ManualXmlReply(op, req, nullptr);
                    manualPropfindReplies.append(QPointer<ManualXmlReply>{manualReply});
                    reply = manualReply;
                } else {
                    reply = new FakePayloadReply(op, req, {}, nullptr);
                }
            } else if (path.endsWith(ShellExtensionsServer::getFetchThumbnailPath())) {
                const auto urlQuery = QUrlQuery(req.url());
                const auto fileId = urlQuery.queryItemValue(QStringLiteral("fileId"));
                const auto x = urlQuery.queryItemValue(QStringLiteral("x")).toInt();
                const auto y = urlQuery.queryItemValue(QStringLiteral("y")).toInt();
                requestedPreviewFileIds.append(fileId);
                if (fileId.isEmpty() || x <= 0 || y <= 0) {
                    reply = new FakePayloadReply(op, req, {}, nullptr);
                } else {
                    auto byteArray = previewPayloadByFileId.value(fileId);
                    if (byteArray.isEmpty()) {
                        const auto foundImageIt = dummyImages.find(currentImage);
                        if (foundImageIt != dummyImages.end()) {
                            byteArray = foundImageIt.value();
                        }
                        currentImage.clear();
                    }

                    if (previewDelayMs > 0) {
                        ++activePreviewCount;
                        peakPreviewCount = qMax(peakPreviewCount, activePreviewCount);
                        reply = new DelayedPreviewReply(
                            op,
                            req,
                            byteArray,
                            previewDelayMs,
                            [this]() {
                                --activePreviewCount;
                            },
                            [this]() {
                                --activePreviewCount;
                                ++abortedPreviewCount;
                            },
                            nullptr);
                    } else {
                        auto fakePayloadReply = new FakePayloadReply(op, req, byteArray, nullptr);

                        QMap<QNetworkRequest::KnownHeaders, QByteArray> additionalHeaders = {{QNetworkRequest::KnownHeaders::ContentTypeHeader, "image/jpeg"}};
                        fakePayloadReply->_additionalHeaders = additionalHeaders;

                        reply = fakePayloadReply;
                    }
                }
            } else {
                reply = new FakePayloadReply(op, req, {}, nullptr);
            }

            return reply;
        });
    };

    void testRequestThumbnails()
    {
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());

        FolderMan *folderman = FolderMan::instance();
        QVERIFY(folderman);
        auto folder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(folder);

        folder->setVirtualFilesEnabled(true);

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        ItemCompletedSpy completeSpy(fakeFolder);

        auto cleanup = [&]() {
            completeSpy.clear();
        };
        cleanup();

        // Create a virtual file for remote files
        for (const auto &dummyImageName : dummmyImageNames) {
            fakeFolder.remoteModifier().insert(dummyImageName, 256);
        }
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        cleanup();
        // just add records from fake folder's journal to real one's to make test work
        SyncJournalFileRecord record;
        auto realFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(realFolder);
        for (const auto &dummyImageName : dummmyImageNames) {
            if (fakeFolder.syncJournal().getFileRecord(dummyImageName, &record)) {
                QVERIFY(realFolder->journalDb()->setFileRecord(record));
            }
        }

        // #1 Test every fake image fetching. Everything must succeed.
        for (const auto &dummyImageName : dummmyImageNames) {
            QEventLoop loop;
            QByteArray thumbnailReplyData;
            currentImage = dummyImageName;
            // emulate thumbnail request from a separate thread (just like the real shell extension does)
            std::thread t([&] {
                VfsShellExtensions::ThumbnailProviderIpc thumbnailProviderIpc;
                thumbnailReplyData = thumbnailProviderIpc.fetchThumbnailForFile(fakeFolder.localPath() + dummyImageName, QSize(256, 256));
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            });
            loop.exec();
            t.detach();
            QVERIFY(!thumbnailReplyData.isEmpty());
            const auto imageFromData = QImage::fromData(thumbnailReplyData);
            QVERIFY(!imageFromData.isNull());
        }

        // #2 Test wrong image fetching. It must fail.
        QEventLoop loop;
        QByteArray thumbnailReplyData;
        std::thread t1([&] {
            VfsShellExtensions::ThumbnailProviderIpc thumbnailProviderIpc;
            thumbnailReplyData = thumbnailProviderIpc.fetchThumbnailForFile(fakeFolder.localPath() + QStringLiteral("A/photos/wrong.jpg"), QSize(256, 256));
            QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
        });
        loop.exec();
        t1.detach();
        QVERIFY(thumbnailReplyData.isEmpty());

        // #3 Test one image fetching, but set incorrect size. It must fail.
        currentImage = dummyImages.keys().first();
        std::thread t2([&] {
            VfsShellExtensions::ThumbnailProviderIpc thumbnailProviderIpc;
            thumbnailReplyData = thumbnailProviderIpc.fetchThumbnailForFile(fakeFolder.localPath() + currentImage, {});
            QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
        });
        loop.exec();
        t2.detach();
        QVERIFY(thumbnailReplyData.isEmpty());
    }

    void testRequestCustomStates()
    {
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());

        FolderMan *folderman = FolderMan::instance();
        QVERIFY(folderman);
        auto folder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(folder);

        folder->setVirtualFilesEnabled(true);

        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        // just add records from fake folder's journal to real one's to make test work
        SyncJournalFileRecord record;
        auto realFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(realFolder);
        for (auto it = std::begin(dummyFileStates); it != std::end(dummyFileStates); ++it) {
            if (fakeFolder.syncJournal().getFileRecord(it.key(), &record)) {
                record._isShared = it.value()._isShared;
                if (record._isShared) {
                    record._remotePerm.setPermission(OCC::RemotePermissions::Permissions::IsShared);
                }
                record._lockstate._locked = it.value()._isLocked;
                if (record._lockstate._locked) {
                    record._lockstate._lockOwnerId = "admin@example.cloud.com";
                    record._lockstate._lockOwnerDisplayName = "Admin";
                    record._lockstate._lockOwnerType = static_cast<int>(SyncFileItem::LockOwnerType::UserLock);
                    record._lockstate._lockTime = QDateTime::currentMSecsSinceEpoch();
                    record._lockstate._lockTimeout = 1000 * 60 * 60;
                }
                QVERIFY(fakeFolder.syncJournal().setFileRecord(record));
                QVERIFY(realFolder->journalDb()->setFileRecord(record));
            }
        }

        QSignalSpy propfindRequestedSpy(this, &TestCfApiShellExtensionsIPC::propfindRequested);

        // #1 Test every file's states fetching. Everything must succeed.
        for (auto it = std::cbegin(dummyFileStates); it != std::cend(dummyFileStates); ++it) {
            QEventLoop loop;
            QVariantList customStates;
            std::thread t([&] {
                VfsShellExtensions::CustomStateProviderIpc customStateProviderIpc;
                customStates = customStateProviderIpc.fetchCustomStatesForFile(fakeFolder.localPath() + it.key());
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            });
            loop.exec();
            t.detach();

            if (!customStates.isEmpty()) {
                const auto lockedIndex = QString(CUSTOM_STATE_ICON_LOCKED_INDEX).toInt() - QString(CUSTOM_STATE_ICON_INDEX_OFFSET).toInt();
                const auto sharedIndex = QString(CUSTOM_STATE_ICON_SHARED_INDEX).toInt() - QString(CUSTOM_STATE_ICON_INDEX_OFFSET).toInt();

                if (customStates.contains(lockedIndex) && customStates.contains(sharedIndex)) {
                    QVERIFY(it.value()._isLocked && it.value()._isShared);
                }
                if (customStates.contains(lockedIndex)) {
                    QVERIFY(it.value()._isLocked);
                }
                if (customStates.contains(sharedIndex)) {
                    QVERIFY(it.value()._isShared);
                }
            }

            QVERIFY(!customStates.isEmpty() || (!it.value()._isLocked && !it.value()._isShared));
        }
        QVERIFY(propfindRequestedSpy.isEmpty());

        // #2 Test wrong file's states fetching. It must fail.
        QEventLoop loop;
        QVariantList customStates;
        std::thread t1([&] {
            VfsShellExtensions::CustomStateProviderIpc customStateProviderIpc;
            customStates = customStateProviderIpc.fetchCustomStatesForFile(fakeFolder.localPath() + QStringLiteral("A/files/wrong.jpg"));
            QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
        });
        loop.exec();
        t1.detach();
        QVERIFY(customStates.isEmpty());
        QVERIFY(propfindRequestedSpy.isEmpty());

        // #3 Test wrong file states fetching. It must fail.
        customStates.clear();
        std::thread t2([&] {
            VfsShellExtensions::CustomStateProviderIpc customStateProviderIpc;
            customStates =
                customStateProviderIpc.fetchCustomStatesForFile(fakeFolder.localPath() + QStringLiteral("A/files/test_non_shared_and_non_locked_file.txt"));
            QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
        });
        loop.exec();
        t2.detach();
        QVERIFY(customStates.isEmpty());
        QVERIFY(propfindRequestedSpy.isEmpty());

        // reset all share states to make sure we'll get new states when fetching
        for (auto it = std::begin(dummyFileStates); it != std::end(dummyFileStates); ++it) {
            if (fakeFolder.syncJournal().getFileRecord(it.key(), &record)) {
                record._remotePerm.unsetPermission(OCC::RemotePermissions::Permissions::IsShared);
                record._isShared = false;
                QVERIFY(fakeFolder.syncJournal().setFileRecord(record));
                QVERIFY(realFolder->journalDb()->setFileRecord(record));
            }
        }
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());
        //

        // wait enough time to make shares' state invalid
        QTest::qWait(shellExtensionServerOverrideIntervalMs + 1000);
        propfindRequestedSpy.clear();

        // #4 Test every file's states fetching. Everything must succeed.
        for (auto it = std::cbegin(dummyFileStates); it != std::cend(dummyFileStates); ++it) {
            QEventLoop loop;
            QVariantList customStates;
            std::thread t([&] {
                VfsShellExtensions::CustomStateProviderIpc customStateProviderIpc;
                customStates = customStateProviderIpc.fetchCustomStatesForFile(fakeFolder.localPath() + it.key());
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            });
            loop.exec();
            t.detach();
        }
        QCOMPARE(propfindRequestedSpy.count(), dummyFileStates.size());
    }

    void testSyncRootPathMatching()
    {
        QVERIFY(VfsShellExtensions::isPathWithinSyncRoot(R"(C:\Users\admin\Nextcloud\Photos\a.jpg)"_L1, R"(C:\Users\admin\Nextcloud\)"_L1));
        QVERIFY(VfsShellExtensions::isPathWithinSyncRoot(R"(c:\users\admin\nextcloud\Photos\a.jpg)"_L1, R"(C:\Users\admin\Nextcloud)"_L1));
        QVERIFY(VfsShellExtensions::isPathWithinSyncRoot(R"(C:\Users\admin\Nextcloud)"_L1, R"(C:\Users\admin\Nextcloud\)"_L1));
        QVERIFY(!VfsShellExtensions::isPathWithinSyncRoot(R"(C:\Users\admin\Nextcloud2\Photos\a.jpg)"_L1, R"(C:\Users\admin\Nextcloud)"_L1));
        QVERIFY(!VfsShellExtensions::isPathWithinSyncRoot(R"(C:\Users\admin\Nextcloud\Photos\a.jpg)"_L1, QString{}));
    }

    void testThumbnailUsesNumericFileIdSkipsDirectoriesAndReadsLargePayload()
    {
        auto *const realFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(realFolder);

        const auto photoDirRel = QString{QString::fromLatin1(roootFolderName) + '/'_L1 + QString::fromLatin1(imagesFolderName)};
        const auto sampleImageRel = dummmyImageNames.first();

        auto dirRecord = SyncJournalFileRecord{};
        QVERIFY(fakeFolder.syncJournal().getFileRecord(photoDirRel, &dirRecord));
        QVERIFY(dirRecord.isValid());
        QVERIFY(dirRecord.isDirectory());
        QVERIFY(realFolder->journalDb()->setFileRecord(dirRecord));

        auto fileRecord = SyncJournalFileRecord{};
        QVERIFY(realFolder->journalDb()->getFileRecord(sampleImageRel, &fileRecord));
        QVERIFY(fileRecord.isValid());
        fileRecord._fileId = "00021543ocpv98t65z3g"_ba;
        QVERIFY(realFolder->journalDb()->setFileRecord(fileRecord));

        const auto largePng = makeLargeNonTrivialPng(320, 320);
        QVERIFY2(largePng.size() > 96 * 1024, "Test PNG must exceed a single Windows named-pipe chunk");

        requestedPreviewFileIds.clear();
        previewPayloadByFileId.clear();
        previewDelayMs = 0;
        previewPayloadByFileId.insert("00021543"_L1, largePng);

        // #1 Directory request must be rejected without issuing any /core/preview HTTP request.
        {
            auto loop = QEventLoop{};
            auto dirReply = QByteArray{};
            auto worker = std::thread{[&]() {
                auto ipc = VfsShellExtensions::ThumbnailProviderIpc{};
                dirReply = ipc.fetchThumbnailForFile(fakeFolder.localPath() + photoDirRel, QSize{256, 256});
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            }};
            loop.exec();
            worker.join();
            QVERIFY(dirReply.isEmpty());
            QVERIFY(requestedPreviewFileIds.isEmpty());
        }

        // #2 Composite _fileId must be stripped to numeric fileId, and >96 KB payload must survive multi-chunk IPC intact.
        {
            auto loop = QEventLoop{};
            auto thumbReply = QByteArray{};
            auto altCasePath = QString{fakeFolder.localPath() + sampleImageRel};
            if (!altCasePath.isEmpty()) {
                altCasePath[0] = altCasePath[0].isUpper() ? altCasePath[0].toLower() : altCasePath[0].toUpper();
            }
            auto worker = std::thread{[&]() {
                auto ipc = VfsShellExtensions::ThumbnailProviderIpc{};
                thumbReply = ipc.fetchThumbnailForFile(altCasePath, QSize{256, 256});
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            }};
            loop.exec();
            worker.join();
            QCOMPARE(requestedPreviewFileIds, QStringList{"00021543"_L1});
            QCOMPARE(thumbReply, largePng);
            QVERIFY(!QImage::fromData(thumbReply).isNull());
        }

        previewPayloadByFileId.clear();
    }

    void testConcurrentThumbnailsCustomStatesAndDisconnectCancellation()
    {
        auto *const realFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(realFolder);

        const auto sampleImageRel = dummmyImageNames.first();
        const auto sampleStateRel = dummyFileStates.keys().first();
        const auto smallPng = dummyImages.value(dummmyImageNames.at(1));
        QVERIFY(!smallPng.isEmpty());

        auto fileRecord = SyncJournalFileRecord{};
        QVERIFY(realFolder->journalDb()->getFileRecord(sampleImageRel, &fileRecord));
        fileRecord._fileId = "00099001ocpv98t65z3g"_ba;
        QVERIFY(realFolder->journalDb()->setFileRecord(fileRecord));

        auto stateRecord = SyncJournalFileRecord{};
        QVERIFY(realFolder->journalDb()->getFileRecord(sampleStateRel, &stateRecord));
        stateRecord._lockstate._locked = true;
        stateRecord._lastShareStateFetchedTimestamp = QDateTime::currentMSecsSinceEpoch();
        QVERIFY(realFolder->journalDb()->setFileRecord(stateRecord));

        constexpr auto maxConcurrent = 4;
        constexpr auto totalThumbnailWorkers = 8;
        constexpr auto totalStateWorkers = 4;
        constexpr auto replyDelayMs = 600;
        constexpr auto maxAllowedCustomStateMs = 450;

        _shellExtensionsServer->setMaxConcurrentThumbnailRequests(maxConcurrent);
        requestedPreviewFileIds.clear();
        previewPayloadByFileId.clear();
        previewPayloadByFileId.insert("00099001"_L1, smallPng);
        previewDelayMs = replyDelayMs;
        activePreviewCount = 0;
        peakPreviewCount = 0;
        abortedPreviewCount = 0;

        // #1 Run 8 concurrent thumbnail workers + 4 concurrent custom-state workers simultaneously.
        {
            auto loop = QEventLoop{};
            auto remaining = std::atomic<int>{totalThumbnailWorkers + totalStateWorkers};
            auto thumbSucceeded = std::atomic<int>{0};
            auto stateSucceeded = std::atomic<int>{0};
            auto maxStateMs = std::atomic<qint64>{0};

            auto workers = std::vector<std::thread>{};
            workers.reserve(totalThumbnailWorkers + totalStateWorkers);

            for (auto i = 0; i < totalThumbnailWorkers; ++i) {
                workers.emplace_back([&]() {
                    auto ipc = VfsShellExtensions::ThumbnailProviderIpc{};
                    const auto bytes = ipc.fetchThumbnailForFile(fakeFolder.localPath() + sampleImageRel, QSize{256, 256});
                    if (bytes == smallPng) {
                        ++thumbSucceeded;
                    }
                    if (--remaining == 0) {
                        QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
                    }
                });
            }

            for (auto i = 0; i < totalStateWorkers; ++i) {
                workers.emplace_back([&]() {
                    auto elapsed = QElapsedTimer{};
                    elapsed.start();
                    auto ipc = VfsShellExtensions::CustomStateProviderIpc{};
                    const auto states = ipc.fetchCustomStatesForFile(fakeFolder.localPath() + sampleStateRel);
                    const auto tookMs = elapsed.elapsed();
                    auto prev = maxStateMs.load();
                    while (tookMs > prev && !maxStateMs.compare_exchange_weak(prev, tookMs)) { }
                    if (!states.isEmpty()) {
                        ++stateSucceeded;
                    }
                    if (--remaining == 0) {
                        QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
                    }
                });
            }

            loop.exec();
            for (auto &w : workers) {
                w.join();
            }

            QCOMPARE(thumbSucceeded.load(), totalThumbnailWorkers);
            QCOMPARE(stateSucceeded.load(), totalStateWorkers);
            QVERIFY2(peakPreviewCount > 1, "Thumbnail requests must execute concurrently");
            QVERIFY2(peakPreviewCount <= maxConcurrent, "Concurrency cap must bound in-flight /core/preview jobs");
            QCOMPARE(activePreviewCount, 0);
            QVERIFY2(maxStateMs.load() < maxAllowedCustomStateMs, "CustomState requests must not be blocked by slow thumbnails");
        }

        // #2 Disconnecting a client while its thumbnail HTTP job is in flight must abort the job and release its slot.
        {
            _shellExtensionsServer->setMaxConcurrentThumbnailRequests(1);
            previewDelayMs = 5000;
            abortedPreviewCount = 0;

            auto client = QLocalSocket{};
            client.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            QTRY_COMPARE_WITH_TIMEOUT(client.state(), QLocalSocket::ConnectedState, 2000);

            const auto sampleImageFullPath = QString{fakeFolder.localPath() + sampleImageRel};
            const auto reqMsg = QVariantMap{
                {VfsShellExtensions::Protocol::ThumbnailProviderRequestKey,
                 QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, sampleImageFullPath},
                             {VfsShellExtensions::Protocol::ThumbnailProviderRequestFileSizeKey, QVariantMap{{"width"_L1, 256}, {"height"_L1, 256}}}}}};
            const auto payload = VfsShellExtensions::Protocol::createJsonMessage(reqMsg);
            QCOMPARE(client.write(payload), payload.size());

            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 1, 2000);
            client.abort();
            QTRY_COMPARE_WITH_TIMEOUT(abortedPreviewCount, 1, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 0, 2000);

            // Confirm the released slot serves the next request cleanly.
            previewDelayMs = 0;
            auto loop = QEventLoop{};
            auto followUp = QByteArray{};
            auto worker = std::thread{[&]() {
                auto ipc = VfsShellExtensions::ThumbnailProviderIpc{};
                followUp = ipc.fetchThumbnailForFile(fakeFolder.localPath() + sampleImageRel, QSize{256, 256});
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            }};
            loop.exec();
            worker.join();
            QCOMPARE(followUp, smallPng);
        }

        previewDelayMs = 0;
        previewPayloadByFileId.clear();
        _shellExtensionsServer->setMaxConcurrentThumbnailRequests(4);
    }

    void testThumbnailProviderInitAlphaAndFolderHandling()
    {
        // #1 Transparent PNG must produce a 32-bit DIB preserving true alpha (not flattened onto opaque black).
        {
            auto transparentImg = QImage{8, 8, QImage::Format_ARGB32};
            transparentImg.fill(Qt::transparent);
            transparentImg.setPixelColor(0, 0, QColor(0, 0, 0, 0));
            transparentImg.setPixelColor(1, 0, QColor(255, 80, 40, 128));
            transparentImg.setPixelColor(2, 0, QColor(10, 20, 30, 255));

            auto pngBytes = QByteArray{};
            auto buffer = QBuffer{&pngBytes};
            QVERIFY(buffer.open(QIODevice::WriteOnly));
            QVERIFY(transparentImg.save(&buffer, "PNG"));

            const auto [hBitmap, alphaType] = VfsShellExtensions::hBitmapAndAlphaTypeFromData(pngBytes);
            QVERIFY(hBitmap != nullptr);
            QCOMPARE(alphaType, WTSAT_ARGB);

            auto ds = DIBSECTION{};
            QCOMPARE(::GetObject(hBitmap, sizeof(ds), &ds), static_cast<int>(sizeof(ds)));
            QCOMPARE(ds.dsBm.bmBitsPixel, WORD{32});
            QVERIFY(ds.dsBm.bmBits != nullptr);
            QCOMPARE(ds.dsBmih.biWidth, LONG{8});
            QCOMPARE(qAbs(ds.dsBmih.biHeight), LONG{8});

            const auto *const pixels = static_cast<const quint32 *>(ds.dsBm.bmBits);
            // Top-down premultiplied 32-bit BGRA DIB (0xAARRGGBB).
            QCOMPARE(pixels[0], quint32{0});
            QCOMPARE(pixels[1] >> 24, quint32{128});
            const auto pr = (pixels[1] >> 16) & 0xFFu;
            const auto pg = (pixels[1] >> 8) & 0xFFu;
            const auto pb = pixels[1] & 0xFFu;
            QVERIFY2(pr >= 127 && pr <= 129, "Red channel must be premultiplied by alpha 128");
            QVERIFY2(pg >= 39 && pg <= 41, "Green channel must be premultiplied by alpha 128");
            QVERIFY2(pb >= 19 && pb <= 21, "Blue channel must be premultiplied by alpha 128");
            QCOMPARE(pixels[2] >> 24, quint32{255});

            ::DeleteObject(hBitmap);
        }

        // #1b Large decoded source images must be scaled down to the requested thumbnail bound before DIB allocation.
        {
            auto bigImg = QImage{4000, 2000, QImage::Format_RGB32};
            bigImg.fill(Qt::blue);
            auto bigPng = QByteArray{};
            auto buffer = QBuffer{&bigPng};
            QVERIFY(buffer.open(QIODevice::WriteOnly));
            QVERIFY(bigImg.save(&buffer, "PNG"));

            const auto [hBitmap, alphaType] = VfsShellExtensions::hBitmapAndAlphaTypeFromData(bigPng, 256);
            QVERIFY(hBitmap != nullptr);
            QCOMPARE(alphaType, WTSAT_RGB);
            auto ds = DIBSECTION{};
            QCOMPARE(::GetObject(hBitmap, sizeof(ds), &ds), static_cast<int>(sizeof(ds)));
            QCOMPARE(ds.dsBmih.biWidth, LONG{256});
            QCOMPARE(qAbs(ds.dsBmih.biHeight), LONG{128});
            ::DeleteObject(hBitmap);
        }

        // #2 Opaque JPEG must produce a 32-bit DIB with WTSAT_RGB.
        {
            const auto jpgBytes = dummyImages.value(dummmyImageNames.first());
            QVERIFY(!jpgBytes.isEmpty());
            const auto [hBitmap, alphaType] = VfsShellExtensions::hBitmapAndAlphaTypeFromData(jpgBytes);
            QVERIFY(hBitmap != nullptr);
            QCOMPARE(alphaType, WTSAT_RGB);
            auto ds = DIBSECTION{};
            QCOMPARE(::GetObject(hBitmap, sizeof(ds), &ds), static_cast<int>(sizeof(ds)));
            QCOMPARE(ds.dsBm.bmBitsPixel, WORD{32});
            ::DeleteObject(hBitmap);
        }

        // #3 ThumbnailProvider enforces single Initialize(), rejects re-init with ERROR_ALREADY_INITIALIZED,
        // skips real folders (SFGAO_FOLDER without SFGAO_STREAM), and accepts ZIPs (SFGAO_FOLDER | SFGAO_STREAM).
        {
            auto *const provider = new VfsShellExtensions::ThumbnailProvider();
            HBITMAP bmp = nullptr;
            WTS_ALPHATYPE alpha = WTSAT_UNKNOWN;
            QCOMPARE(provider->GetThumbnail(256, &bmp, &alpha), WTS_E_FAILEDEXTRACTION);

            auto *const folderItem = new FakeShellItem("C:\\Sync\\MyFolder"_L1, SFGAO_FOLDER);
            QCOMPARE(provider->Initialize(folderItem, STGM_READ), S_OK);
            QCOMPARE(provider->Initialize(folderItem, STGM_READ), HRESULT_FROM_WIN32(ERROR_ALREADY_INITIALIZED));
            QCOMPARE(provider->GetThumbnail(256, &bmp, &alpha), WTS_E_FAILEDEXTRACTION);
            folderItem->Release();
            provider->Release();

            auto *const zipProvider = new VfsShellExtensions::ThumbnailProvider();
            auto *const zipItem = new FakeShellItem(QString{fakeFolder.localPath() + dummmyImageNames.first()}, SFGAO_FOLDER | SFGAO_STREAM);
            QCOMPARE(zipProvider->Initialize(zipItem, STGM_READ), S_OK);
            QCOMPARE(zipProvider->Initialize(zipItem, STGM_READ), HRESULT_FROM_WIN32(ERROR_ALREADY_INITIALIZED));
            zipItem->Release();
            zipProvider->Release();
        }
    }

    void testNumericFileIdWithDigitLeadingInstanceIdAndAdmissionCaps()
    {
        auto *const realFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(realFolder);

        const auto sampleImageRel = dummmyImageNames.first();
        const auto smallPng = dummyImages.value(dummmyImageNames.at(1));
        QVERIFY(!smallPng.isEmpty());

        const auto setFolderInstanceId = [](Folder *folder, const QByteArray &instanceId) {
            QMetaObject::invokeMethod(folder, "rootFileIdReceivedFromSyncEngine", Qt::DirectConnection, Q_ARG(qint64, 1), Q_ARG(QByteArray, instanceId));
        };

        // #1 Digit-leading instanceId ("12345abcde" and "1abcde") must be stripped cleanly (#11192),
        // deferred when ambiguous on a pre-upgrade journal before first sync (both leading-zero and
        // non-leading-zero >8-digit prefixes), and survive restart.
        auto fileRecord = SyncJournalFileRecord{};
        QVERIFY(realFolder->journalDb()->getFileRecord(sampleImageRel, &fileRecord));
        const auto originalFileId = fileRecord._fileId;
        const auto restoreSampleRecord = qScopeGuard([&]() {
            previewPayloadByFileId.clear();
            previewDelayMs = 0;
            fileRecord._fileId = originalFileId;
            realFolder->journalDb()->setFileRecord(fileRecord);
            setFolderInstanceId(realFolder, QByteArray{});
        });

        const auto fetchBlocking = [this](const QString &relativePath, const QSize &size) {
            auto loop = QEventLoop{};
            auto bytes = QByteArray{};
            const auto fullPath = QString{fakeFolder.localPath() + relativePath};
            auto worker = std::thread{[&]() {
                auto ipc = VfsShellExtensions::ThumbnailProviderIpc{};
                bytes = ipc.fetchThumbnailForFile(fullPath, size);
                QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
            }};
            loop.exec();
            worker.join();
            return bytes;
        };

        // Before instanceId is persisted, any >8-digit prefix is ambiguous and must be deferred:
        // (a) leading-zero "00021543" + "12345abcde" must not request "0002154312345".
        fileRecord._fileId = "0002154312345abcde"_ba;
        QVERIFY(realFolder->journalDb()->setFileRecord(fileRecord));
        setFolderInstanceId(realFolder, QByteArray{});
        requestedPreviewFileIds.clear();
        previewPayloadByFileId.clear();
        previewDelayMs = 0;
        QVERIFY(fetchBlocking(sampleImageRel, QSize{256, 256}).isEmpty());
        QVERIFY(requestedPreviewFileIds.isEmpty());

        // (b) non-leading-zero "12345678" + "1abcde" ("123456781abcde") could equally be
        // "123456781" + "abcde" and must also be deferred until discovery persists rootFileIdInstanceId.
        fileRecord._fileId = "123456781abcde"_ba;
        QVERIFY(realFolder->journalDb()->setFileRecord(fileRecord));
        QVERIFY(fetchBlocking(sampleImageRel, QSize{256, 256}).isEmpty());
        QVERIFY(requestedPreviewFileIds.isEmpty());

        // Once instanceId is known, "123456781abcde" resolves accurately for both possible suffixes.
        setFolderInstanceId(realFolder, "1abcde"_ba);
        previewPayloadByFileId.insert("12345678"_L1, smallPng);
        QCOMPARE(fetchBlocking(sampleImageRel, QSize{256, 256}), smallPng);
        QCOMPARE(requestedPreviewFileIds, QStringList{"12345678"_L1});

        requestedPreviewFileIds.clear();
        previewPayloadByFileId.clear();
        setFolderInstanceId(realFolder, "abcde"_ba);
        previewPayloadByFileId.insert("123456781"_L1, smallPng);
        QCOMPARE(fetchBlocking(sampleImageRel, QSize{256, 256}), smallPng);
        QCOMPARE(requestedPreviewFileIds, QStringList{"123456781"_L1});

        fileRecord._fileId = "0002154312345abcde"_ba;
        QVERIFY(realFolder->journalDb()->setFileRecord(fileRecord));
        setFolderInstanceId(realFolder, "12345abcde"_ba);

        {
            auto restartDir = QTemporaryDir{};
            QVERIFY(restartDir.isValid());
            auto restartDef = folderDefinition(restartDir.path());
            restartDef.targetPath = "/"_L1;
            restartDef.alias = "restart-instanceid"_L1;
            auto *const firstFolder = FolderMan::instance()->addFolder(accountState, restartDef);
            QVERIFY(firstFolder);
            firstFolder->setSyncPaused(true);
            setFolderInstanceId(firstFolder, "12345abcde"_ba);

            auto restartRec = SyncJournalFileRecord{};
            restartRec._path = "restarted.png"_ba;
            restartRec._fileId = "0002154312345abcde"_ba;
            restartRec._etag = "etag-restart"_ba;
            restartRec._modtime = 1700000000;
            restartRec._type = ItemTypeVirtualFile;
            QVERIFY(firstFolder->journalDb()->setFileRecord(restartRec));
            firstFolder->journalDb()->commit("persist restart test"_L1, false);
            firstFolder->journalDb()->walCheckpoint();
            const auto dbPath = firstFolder->journalDb()->databaseFilePath();

            // Simulate a clean restart: unload and destroy the folder while keeping its journal intact,
            // then reopen via addFolderInternal() (the exact path FolderMan::setupFoldersHelper() uses).
            restartDef.journalPath = QFileInfo(dbPath).fileName();
            FolderMan::instance()->unloadFolder(firstFolder);
            delete firstFolder;
            QVERIFY(QFile::exists(dbPath));

            auto vfs = createVfsFromPlugin(restartDef.virtualFilesMode);
            QVERIFY(vfs != nullptr);
            auto *const restartedFolder = FolderMan::instance()->addFolderInternal(restartDef, accountState, std::move(vfs));
            QVERIFY(restartedFolder);
            const auto cleanupRestartedFolder = qScopeGuard([restartedFolder]() {
                FolderMan::instance()->removeFolder(restartedFolder);
            });
            restartedFolder->setSyncPaused(true);
            QCOMPARE(restartedFolder->rootFileIdInstanceId(), "12345abcde"_ba);

            // Verify thumbnail preview resolves "00021543" from the reopened journal before discovery runs.
            requestedPreviewFileIds.clear();
            previewPayloadByFileId.clear();
            previewDelayMs = 0;
            previewPayloadByFileId.insert("00021543"_L1, smallPng);
            {
                auto loop = QEventLoop{};
                auto bytes = QByteArray{};
                const auto fullRestartPath = QString{restartedFolder->path() + "restarted.png"_L1};
                auto worker = std::thread{[&]() {
                    auto ipc = VfsShellExtensions::ThumbnailProviderIpc{};
                    bytes = ipc.fetchThumbnailForFile(fullRestartPath, QSize{256, 256});
                    QMetaObject::invokeMethod(&loop, &QEventLoop::quit, Qt::QueuedConnection);
                }};
                loop.exec();
                worker.join();
                QCOMPARE(bytes, smallPng);
                QCOMPARE(requestedPreviewFileIds, QStringList{"00021543"_L1});
            }
        }

        // #1b BoundedThumbnailJob must reset partial bytes and enforce byte limits across retry/redirect replacement replies.
        {
            // Account::setCredentials takes ownership of the QNAM via QSharedPointer(..., &QObject::deleteLater).
            auto *const retryQnam = new FakeQNAM({});
            const auto clearRetryOverride = qScopeGuard([retryQnam]() {
                retryQnam->setOverride({});
            });
            auto attempt = 0;
            retryQnam->setOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
                ++attempt;
                if (attempt == 1) {
                    return new RedirectingPartialReply(op, req, "PARTIAL_GARBAGE"_ba, QUrl("http://example.de/redirected"_L1), nullptr);
                }
                auto *const secondReply = new FakePayloadReply(op, req, smallPng, nullptr);
                secondReply->_additionalHeaders = {{QNetworkRequest::ContentTypeHeader, "image/png"_ba}};
                return secondReply;
            });

            auto retryAccount = OCC::Account::create();
            retryAccount->setCredentials(new FakeCredentials{retryQnam});
            retryAccount->setUrl(QUrl("http://example.de"_L1));

            auto *const job = new BoundedThumbnailJob(retryAccount, smallPng.size() + 1024);
            auto finishedLoop = QEventLoop{};
            auto receivedBytes = QByteArray{};
            auto wasOversized = false;
            connect(job, &SimpleNetworkJob::finishedSignal, &finishedLoop, [&](QNetworkReply *) {
                receivedBytes = job->responseData();
                wasOversized = job->isOversized();
                finishedLoop.quit();
            });
            job->startRequest("GET"_ba, QUrl("http://example.de/index.php/core/preview?fileId=1"_L1));
            finishedLoop.exec();
            QCOMPARE(attempt, 2);
            QVERIFY(!wasOversized);
            QCOMPARE(receivedBytes, smallPng);

            // Second attempt exceeding maxResponseBytes must still be rejected.
            attempt = 0;
            auto *const tightJob = new BoundedThumbnailJob(retryAccount, 16);
            auto tightLoop = QEventLoop{};
            auto tightOversized = false;
            connect(tightJob, &SimpleNetworkJob::finishedSignal, &tightLoop, [&](QNetworkReply *) {
                tightOversized = tightJob->isOversized();
                tightLoop.quit();
            });
            tightJob->startRequest("GET"_ba, QUrl("http://example.de/index.php/core/preview?fileId=1"_L1));
            tightLoop.exec();
            QCOMPARE(attempt, 2);
            QVERIFY(tightOversized);
        }

        requestedPreviewFileIds.clear();
        previewPayloadByFileId.clear();
        previewDelayMs = 0;
        previewPayloadByFileId.insert("00021543"_L1, smallPng);

        QCOMPARE(fetchBlocking(sampleImageRel, QSize{256, 256}), smallPng);
        QCOMPARE(requestedPreviewFileIds, QStringList{"00021543"_L1});

        // #2 Oversized requested dimensions (>2048) must be rejected without issuing any HTTP request.
        requestedPreviewFileIds.clear();
        QVERIFY(fetchBlocking(sampleImageRel, QSize{4096, 4096}).isEmpty());
        QVERIFY(requestedPreviewFileIds.isEmpty());

        // #3 Oversized HTTP response (> maxThumbnailResponseBytes) must be rejected before base64 encoding.
        const auto largePng = makeLargeNonTrivialPng(320, 320);
        QVERIFY(largePng.size() > 64 * 1024);
        previewPayloadByFileId.insert("00021543"_L1, largePng);
        _shellExtensionsServer->setMaxThumbnailResponseBytes(16 * 1024);
        QVERIFY(fetchBlocking(sampleImageRel, QSize{256, 256}).isEmpty());
        _shellExtensionsServer->setMaxThumbnailResponseBytes(4 * 1024 * 1024);

        // #4 Delayed Windows named-pipe reader with a small 4 KiB Qt read buffer must keep >96 KB
        // unread in the OS pipe during the delay and still receive the full payload intact.
        {
            auto client = QLocalSocket{};
            client.setReadBufferSize(4096);
            client.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            QTRY_COMPARE_WITH_TIMEOUT(client.state(), QLocalSocket::ConnectedState, 2000);

            const auto reqMsg = QVariantMap{
                {VfsShellExtensions::Protocol::ThumbnailProviderRequestKey,
                 QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, QString{fakeFolder.localPath() + sampleImageRel}},
                             {VfsShellExtensions::Protocol::ThumbnailProviderRequestFileSizeKey, QVariantMap{{"width"_L1, 256}, {"height"_L1, 256}}}}}};
            const auto payload = VfsShellExtensions::Protocol::createJsonMessage(reqMsg);
            QCOMPARE(client.write(payload), payload.size());

            // Deliberately let the server finish its HTTP job and write the full reply before reading.
            QTest::qWait(250);

            auto raw = QByteArray{};
            auto timer = QElapsedTimer{};
            timer.start();
            while (timer.elapsed() < 3000) {
                QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
                if (client.bytesAvailable() > 0) {
                    raw.append(client.readAll());
                }
                if (!raw.isEmpty() && raw.endsWith('}')) {
                    auto parseErr = QJsonParseError{};
                    const auto doc = QJsonDocument::fromJson(raw, &parseErr);
                    if (parseErr.error == QJsonParseError::NoError && doc.isObject()) {
                        const auto decoded =
                            QByteArray::fromBase64(doc.toVariant().toMap().value(VfsShellExtensions::Protocol::ThumnailProviderDataKey).toByteArray());
                        QCOMPARE(decoded, largePng);
                        break;
                    }
                }
                QTest::qWait(10);
            }
            const auto finalDoc = QJsonDocument::fromJson(raw);
            QVERIFY(finalDoc.isObject());
            const auto finalDecoded =
                QByteArray::fromBase64(finalDoc.toVariant().toMap().value(VfsShellExtensions::Protocol::ThumnailProviderDataKey).toByteArray());
            QCOMPARE(finalDecoded, largePng);
            client.disconnectFromServer();
        }

        // #5 Queue admission cap must reject excess queued requests cleanly.
        {
            _shellExtensionsServer->setMaxConcurrentThumbnailRequests(1);
            _shellExtensionsServer->setMaxPendingThumbnailRequests(1);
            previewPayloadByFileId.insert("00021543"_L1, smallPng);
            previewDelayMs = 2000;
            activePreviewCount = 0;

            auto makeReqPayload = [&]() {
                const auto reqMsg = QVariantMap{
                    {VfsShellExtensions::Protocol::ThumbnailProviderRequestKey,
                     QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, QString{fakeFolder.localPath() + sampleImageRel}},
                                 {VfsShellExtensions::Protocol::ThumbnailProviderRequestFileSizeKey, QVariantMap{{"width"_L1, 128}, {"height"_L1, 128}}}}}};
                return VfsShellExtensions::Protocol::createJsonMessage(reqMsg);
            };

            auto c1 = QLocalSocket{};
            auto c2 = QLocalSocket{};
            auto c3 = QLocalSocket{};
            c1.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            c2.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            c3.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            QTRY_COMPARE_WITH_TIMEOUT(c1.state(), QLocalSocket::ConnectedState, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(c2.state(), QLocalSocket::ConnectedState, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(c3.state(), QLocalSocket::ConnectedState, 2000);

            const auto reqBytes = makeReqPayload();
            QCOMPARE(c1.write(reqBytes), reqBytes.size());
            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 1, 2000);
            QCOMPARE(c2.write(reqBytes), reqBytes.size());
            QTest::qWait(50);
            QCOMPARE(c3.write(reqBytes), reqBytes.size());

            // c3 exceeds maxPending=1 and must receive an immediate empty JSON reply while c1 is still active.
            QTRY_VERIFY_WITH_TIMEOUT(c3.bytesAvailable() > 0, 1500);
            const auto c3Doc = QJsonDocument::fromJson(c3.readAll()).toVariant().toMap();
            QVERIFY(c3Doc.value(VfsShellExtensions::Protocol::ThumnailProviderDataKey).toByteArray().isEmpty());
            QCOMPARE(activePreviewCount, 1);

            c1.abort();
            c2.abort();
            c3.abort();
            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 0, 2000);

            // #5b Queued request must expire on its own deadline even while active slot remains busy.
            _shellExtensionsServer->setMaxPendingThumbnailRequests(8);
            _shellExtensionsServer->setThumbnailRequestDeadlineMs(150);
            auto busyClient = QLocalSocket{};
            auto queuedClient = QLocalSocket{};
            busyClient.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            queuedClient.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            QTRY_COMPARE_WITH_TIMEOUT(busyClient.state(), QLocalSocket::ConnectedState, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(queuedClient.state(), QLocalSocket::ConnectedState, 2000);
            QCOMPARE(busyClient.write(reqBytes), reqBytes.size());
            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 1, 2000);
            QCOMPARE(queuedClient.write(reqBytes), reqBytes.size());
            QTRY_VERIFY_WITH_TIMEOUT(queuedClient.bytesAvailable() > 0, 800);
            const auto queuedDoc = QJsonDocument::fromJson(queuedClient.readAll()).toVariant().toMap();
            QVERIFY(queuedDoc.value(VfsShellExtensions::Protocol::ThumnailProviderDataKey).toByteArray().isEmpty());
            busyClient.abort();
            queuedClient.abort();
            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 0, 2000);

            _shellExtensionsServer->setThumbnailRequestDeadlineMs(10000);
            _shellExtensionsServer->setMaxConcurrentThumbnailRequests(4);
            _shellExtensionsServer->setMaxPendingThumbnailRequests(64);
            previewDelayMs = 0;
        }
    }

    void testCustomStateNonRootRemotePathPerJobIsolationAndShutdown()
    {
        auto *const rootFolder = FolderMan::instance()->folderForPath(fakeFolder.localPath());
        QVERIFY(rootFolder);

        auto teamLocalDir = QTemporaryDir{};
        QVERIFY(teamLocalDir.isValid());
        auto teamDef = folderDefinition(teamLocalDir.path());
        teamDef.targetPath = "/Team"_L1;
        teamDef.alias = "team-nonroot"_L1;
        auto *const teamFolder = FolderMan::instance()->addFolder(accountState, teamDef);
        QVERIFY(teamFolder);
        const auto cleanupCustomStateTest = qScopeGuard([this, teamFolder]() {
            manualPropfindMode = false;
            manualPropfindReplies.clear();
            previewDelayMs = 0;
            FolderMan::instance()->removeFolder(teamFolder);
            if (!_shellExtensionsServer) {
                _shellExtensionsServer.reset(new ShellExtensionsServer);
                _shellExtensionsServer->setIsSharedInvalidationInterval(shellExtensionServerOverrideIntervalMs);
            }
        });
        teamFolder->setSyncPaused(true);

        const auto rootRel = dummyFileStates.keys().first();
        auto rootRec = SyncJournalFileRecord{};
        QVERIFY(rootFolder->journalDb()->getFileRecord(rootRel, &rootRec));
        rootRec._isShared = false;
        rootRec._lockstate._locked = false;
        rootRec._lastShareStateFetchedTimestamp = 0;
        QVERIFY(rootFolder->journalDb()->setFileRecord(rootRec));

        const auto teamRel = "photos/cat.jpg"_L1;
        auto teamRec = SyncJournalFileRecord{};
        teamRec._path = teamRel.toUtf8();
        teamRec._fileId = "00055501ocinst"_ba;
        teamRec._type = ItemTypeVirtualFile;
        teamRec._etag = "etag-cat"_ba;
        teamRec._modtime = 1700000000;
        teamRec._isShared = false;
        teamRec._lastShareStateFetchedTimestamp = 0;
        QVERIFY(teamFolder->journalDb()->setFileRecord(teamRec));

        const auto teamRel2 = "photos/dog.jpg"_L1;
        auto teamRec2 = SyncJournalFileRecord{};
        teamRec2._path = teamRel2.toUtf8();
        teamRec2._fileId = "00055502ocinst"_ba;
        teamRec2._type = ItemTypeVirtualFile;
        teamRec2._etag = "etag-dog"_ba;
        teamRec2._modtime = 1700000000;
        teamRec2._isShared = false;
        teamRec2._lastShareStateFetchedTimestamp = 0;
        QVERIFY(teamFolder->journalDb()->setFileRecord(teamRec2));

        // #1 Overlapping PROPFIND custom-state requests across two folders + two stale records in the same directory:
        // completing folder B first must NOT complete folder A's waiter, same-directory waiter must join and wait,
        // and non-root /Team paths must map cleanly.
        manualPropfindMode = true;
        requestedPropfindPaths.clear();
        manualPropfindReplies.clear();

        auto rootDone = std::atomic<bool>{false};
        auto teamDone = std::atomic<bool>{false};
        auto teamDone2 = std::atomic<bool>{false};
        auto rootStates = QVariantList{};
        auto teamStates = QVariantList{};
        auto teamStates2 = QVariantList{};

        const auto rootFullPath = QString{fakeFolder.localPath() + rootRel};
        const auto teamFullPath = QString{teamFolder->path() + teamRel};
        const auto teamFullPath2 = QString{teamFolder->path() + teamRel2};

        auto rootWorker = std::thread{[&]() {
            auto ipc = VfsShellExtensions::CustomStateProviderIpc{};
            rootStates = ipc.fetchCustomStatesForFile(rootFullPath);
            rootDone.store(true);
        }};
        QTRY_COMPARE_WITH_TIMEOUT(manualPropfindReplies.size(), 1, 2000);

        auto teamWorker = std::thread{[&]() {
            auto ipc = VfsShellExtensions::CustomStateProviderIpc{};
            teamStates = ipc.fetchCustomStatesForFile(teamFullPath);
            teamDone.store(true);
        }};
        QTRY_COMPARE_WITH_TIMEOUT(manualPropfindReplies.size(), 2, 2000);

        auto teamWorker2 = std::thread{[&]() {
            auto ipc = VfsShellExtensions::CustomStateProviderIpc{};
            teamStates2 = ipc.fetchCustomStatesForFile(teamFullPath2);
            teamDone2.store(true);
        }};
        // Second stale request in /Team/photos must join the running LsColJob without starting a 3rd PROPFIND or returning stale data early.
        QTest::qWait(100);
        QCOMPARE(manualPropfindReplies.size(), 2);
        QVERIFY(!teamDone2.load());

        // Verify non-root /Team request did NOT double-prefix /Team/Team/photos.
        const auto teamPropfindPath = requestedPropfindPaths.at(1);
        QVERIFY2(teamPropfindPath.endsWith("/Team/photos"_L1), qPrintable(teamPropfindPath));
        QVERIFY2(!teamPropfindPath.contains("/Team/Team"_L1), qPrintable(teamPropfindPath));

        // Complete folder B's PROPFIND FIRST with a 207 XML marking /Team/photos/cat.jpg and dog.jpg as shared.
        const auto davRoot = account->davPathRoot();
        const auto teamXml = QByteArray{
            "<?xml version=\"1.0\"?>"_ba
            + "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">"_ba
            + "<d:response><d:href>"_ba + davRoot.toUtf8() + "/Team/photos</d:href>"_ba
            + "<d:propstat><d:prop><oc:permissions>RGDNVW</oc:permissions><oc:share-types/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"_ba
            + "<d:response><d:href>"_ba + davRoot.toUtf8() + "/Team/photos/cat.jpg</d:href>"_ba
            + "<d:propstat><d:prop><oc:permissions>S</oc:permissions><oc:share-types/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"_ba
            + "<d:response><d:href>"_ba + davRoot.toUtf8() + "/Team/photos/dog.jpg</d:href>"_ba
            + "<d:propstat><d:prop><oc:permissions>S</oc:permissions><oc:share-types/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"_ba
            + "</d:multistatus>"_ba};
        QVERIFY(manualPropfindReplies.at(1));
        manualPropfindReplies.at(1)->completeWithXml(teamXml);

        QTRY_VERIFY_WITH_TIMEOUT(teamDone.load(), 2000);
        QTRY_VERIFY_WITH_TIMEOUT(teamDone2.load(), 2000);
        // Folder A's waiter MUST still be waiting for folder A's own PROPFIND!
        QTest::qWait(100);
        QVERIFY(!rootDone.load());

        const auto sharedIndex = QString(CUSTOM_STATE_ICON_SHARED_INDEX).toInt() - QString(CUSTOM_STATE_ICON_INDEX_OFFSET).toInt();
        QVERIFY(teamStates.contains(sharedIndex));
        QVERIFY(teamStates2.contains(sharedIndex));

        // Now complete folder A's PROPFIND.
        const auto rootPropfindHref = requestedPropfindPaths.at(0) + '/'_L1 + QFileInfo(rootRel).fileName();
        const auto rootXml = QByteArray{
            "<?xml version=\"1.0\"?>"_ba
            + "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">"_ba
            + "<d:response><d:href>"_ba + rootPropfindHref.toUtf8() + "</d:href>"_ba
            + "<d:propstat><d:prop><oc:permissions>RGDNVW</oc:permissions><oc:share-types/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"_ba
            + "</d:multistatus>"_ba};
        QVERIFY(manualPropfindReplies.at(0));
        manualPropfindReplies.at(0)->completeWithXml(rootXml);

        QTRY_VERIFY_WITH_TIMEOUT(rootDone.load(), 2000);
        rootWorker.join();
        teamWorker.join();
        teamWorker2.join();
        QVERIFY(rootStates.isEmpty());

        // #2 Destroying ShellExtensionsServer while custom-state PROPFIND and active + queued thumbnail sockets
        // are connected must clean up safely without touching destroyed members.
        {
            manualPropfindReplies.clear();
            teamRec._lastShareStateFetchedTimestamp = 0;
            QVERIFY(teamFolder->journalDb()->setFileRecord(teamRec));

            _shellExtensionsServer->setMaxConcurrentThumbnailRequests(1);
            previewDelayMs = 5000;
            activePreviewCount = 0;

            auto stateClient = QLocalSocket{};
            auto thumbActive = QLocalSocket{};
            auto thumbQueued = QLocalSocket{};
            stateClient.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            thumbActive.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            thumbQueued.connectToServer(VfsShellExtensions::serverNameForApplicationNameDefault());
            QTRY_COMPARE_WITH_TIMEOUT(stateClient.state(), QLocalSocket::ConnectedState, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(thumbActive.state(), QLocalSocket::ConnectedState, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(thumbQueued.state(), QLocalSocket::ConnectedState, 2000);

            const auto statePayload = VfsShellExtensions::Protocol::createJsonMessage(QVariantMap{
                {VfsShellExtensions::Protocol::CustomStateProviderRequestKey, QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, teamFullPath}}}});
            const auto thumbPayload = VfsShellExtensions::Protocol::createJsonMessage(QVariantMap{
                {VfsShellExtensions::Protocol::ThumbnailProviderRequestKey,
                 QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, QString{fakeFolder.localPath() + dummmyImageNames.first()}},
                             {VfsShellExtensions::Protocol::ThumbnailProviderRequestFileSizeKey, QVariantMap{{"width"_L1, 256}, {"height"_L1, 256}}}}}});

            QCOMPARE(stateClient.write(statePayload), statePayload.size());
            QCOMPARE(thumbActive.write(thumbPayload), thumbPayload.size());
            QTRY_COMPARE_WITH_TIMEOUT(manualPropfindReplies.size(), 1, 2000);
            QTRY_COMPARE_WITH_TIMEOUT(activePreviewCount, 1, 2000);
            QCOMPARE(thumbQueued.write(thumbPayload), thumbPayload.size());
            QTest::qWait(50);

            // Destroy server while all 3 sockets and both network jobs are still live.
            _shellExtensionsServer.reset();
            QCoreApplication::processEvents(QEventLoop::AllEvents, 100);
            QTest::qWait(50);

            stateClient.abort();
            thumbActive.abort();
            thumbQueued.abort();
        }
    }

    void cleanupTestCase()
    {
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());

        VfsShellExtensions::ThumbnailProviderIpc::overrideServerName.clear();

        if (auto folder = FolderMan::instance()->folderForPath(fakeFolder.localPath())) {
            folder->setVirtualFilesEnabled(false);
        }
        FolderMan::instance()->unloadAndDeleteAllFolders();
        if (auto accountToDelete = OCC::AccountManager::instance()->accounts().first()) {
            OCC::AccountManager::instance()->deleteAccount(accountToDelete.data());
        }
    }
};

bool TestCfApiShellExtensionsIPC::replyWithNoShares = false;

QTEST_GUILESS_MAIN(TestCfApiShellExtensionsIPC)
#include "testcfapishellextensionsipc.moc"
