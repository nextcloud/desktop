/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "customstateprovideripc.h"
#include "common/shellextensionutils.h"
#include "ipccommon.h"

namespace
{
// Bound blocking waits so a stalled IPC call cannot hang Explorer's custom-state queries.
constexpr auto socketTimeoutMs = 10000;
constexpr auto disconnectTimeoutMs = 1000;
constexpr auto maxCustomStateReplyBytes = qint64{256} * 1024;
}

namespace VfsShellExtensions
{

CustomStateProviderIpc::~CustomStateProviderIpc()
{
    disconnectSocketFromServer();
}

QVariantList CustomStateProviderIpc::fetchCustomStatesForFile(const QString &filePath)
{
    const auto mainServerName = getServerNameForPath(filePath);

    if (mainServerName.isEmpty()) {
        return {};
    }

    // #1 Connect to the local server
    if (!connectSocketToServer(mainServerName)) {
        return {};
    }

    const auto messageRequestCustomStatesForFile =
        QVariantMap{{VfsShellExtensions::Protocol::CustomStateProviderRequestKey, QVariantMap{{VfsShellExtensions::Protocol::FilePathKey, filePath}}}};

    // #2 Request custom states for a 'filePath' and read the complete JSON reply
    const auto message = sendIpcRequestAndReadReply(_localSocket, messageRequestCustomStatesForFile, socketTimeoutMs, maxCustomStateReplyBytes);
    disconnectSocketFromServer();

    if (message.isEmpty() || !VfsShellExtensions::Protocol::validateProtocolVersion(message)
        || !message.contains(VfsShellExtensions::Protocol::CustomStateDataKey)) {
        return {};
    }

    return message.value(VfsShellExtensions::Protocol::CustomStateDataKey).toMap().value(VfsShellExtensions::Protocol::CustomStateStatesKey).toList();
}

bool CustomStateProviderIpc::disconnectSocketFromServer()
{
    return disconnectLocalSocket(_localSocket, disconnectTimeoutMs);
}

QString CustomStateProviderIpc::getServerNameForPath(const QString &filePath)
{
    if (!overrideServerName.isEmpty()) {
        return overrideServerName;
    }

    return findServerNameForPath(filePath);
}

bool CustomStateProviderIpc::connectSocketToServer(const QString &serverName)
{
    if (!disconnectSocketFromServer()) {
        return false;
    }
    _localSocket.setServerName(serverName);
    _localSocket.connectToServer();
    return _localSocket.state() == QLocalSocket::ConnectedState || _localSocket.waitForConnected(socketTimeoutMs);
}
QString CustomStateProviderIpc::overrideServerName = {};
}
