/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "thumbnailprovideripc.h"
#include "common/shellextensionutils.h"
#include "ipccommon.h"
#include <QSize>
#include <QString>
#include <QtNetwork/QLocalSocket>

using namespace Qt::StringLiterals;

namespace
{
// Bound blocking waits so a stalled IPC call cannot hang Explorer's thumbnail surrogate.
constexpr auto socketTimeoutMs = 10000;
constexpr auto disconnectTimeoutMs = 1000;
constexpr auto maxThumbnailReplyBytes = qint64{8} * 1024 * 1024;
}

namespace VfsShellExtensions
{

ThumbnailProviderIpc::ThumbnailProviderIpc()
{
    _localSocket.reset(new QLocalSocket());
}
ThumbnailProviderIpc::~ThumbnailProviderIpc()
{
    disconnectSocketFromServer();
}

QByteArray ThumbnailProviderIpc::fetchThumbnailForFile(const QString &filePath, const QSize &size)
{
    QByteArray result;

    const auto mainServerName = getServerNameForPath(filePath);

    if (mainServerName.isEmpty()) {
        return result;
    }

    // #1 Connect to the local server
    if (!connectSocketToServer(mainServerName)) {
        return result;
    }

    const auto messageRequestThumbnailForFile = QVariantMap{{VfsShellExtensions::Protocol::ThumbnailProviderRequestKey,
                                                             QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, filePath},
                                                                         {VfsShellExtensions::Protocol::ThumbnailProviderRequestFileSizeKey,
                                                                          QVariantMap{{"width"_L1, size.width()}, {"height"_L1, size.height()}}}}}};

    // #2 Request a thumbnail of a 'size' for a 'filePath' and read the complete JSON reply
    const auto message = sendIpcRequestAndReadReply(*_localSocket, messageRequestThumbnailForFile, socketTimeoutMs, maxThumbnailReplyBytes);
    disconnectSocketFromServer();

    if (message.isEmpty() || !VfsShellExtensions::Protocol::validateProtocolVersion(message)) {
        return result;
    }

    result = QByteArray::fromBase64(message.value(VfsShellExtensions::Protocol::ThumnailProviderDataKey).toByteArray());
    return result;
}

bool ThumbnailProviderIpc::disconnectSocketFromServer()
{
    return disconnectLocalSocket(*_localSocket, disconnectTimeoutMs);
}

QString ThumbnailProviderIpc::getServerNameForPath(const QString &filePath)
{
    if (!overrideServerName.isEmpty()) {
        return overrideServerName;
    }

    return findServerNameForPath(filePath);
}

bool ThumbnailProviderIpc::connectSocketToServer(const QString &serverName)
{
    if (!disconnectSocketFromServer()) {
        return false;
    }
    _localSocket->setServerName(serverName);
    _localSocket->connectToServer();
    return _localSocket->state() == QLocalSocket::ConnectedState || _localSocket->waitForConnected(socketTimeoutMs);
}
QString ThumbnailProviderIpc::overrideServerName = {};
}
