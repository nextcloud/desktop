/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ipccommon.h"
#include "common/shellextensionutils.h"
#include "common/utility.h"
#include <QDir>
#include <QElapsedTimer>
#include <QJsonDocument>
#include <QJsonParseError>
#include <QtNetwork/QLocalSocket>
#include <optional>

using namespace Qt::StringLiterals;

namespace VfsShellExtensions
{
bool isPathWithinSyncRoot(const QString &filePath, const QString &syncRootPath)
{
    auto normalizedRoot = QDir::fromNativeSeparators(syncRootPath);
    while (normalizedRoot.size() > 1 && normalizedRoot.endsWith('/'_L1)) {
        normalizedRoot.chop(1);
    }
    if (normalizedRoot.isEmpty()) {
        return false;
    }

    const auto normalizedFile = QDir::fromNativeSeparators(filePath);
    if (normalizedFile.compare(normalizedRoot, Qt::CaseInsensitive) == 0) {
        return true;
    }

    return normalizedFile.startsWith(normalizedRoot + '/'_L1, Qt::CaseInsensitive);
}

QString findServerNameForPath(const QString &filePath)
{
    // SyncRootManager Registry key contains all registered folders for Cf API. It will give us the correct name of the
    // current app based on the folder path
    QString serverName;
    constexpr auto syncRootManagerRegKey = R"(SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager)";

    if (OCC::Utility::registryKeyExists(HKEY_LOCAL_MACHINE, syncRootManagerRegKey)) {
        OCC::Utility::registryWalkSubKeys(HKEY_LOCAL_MACHINE, syncRootManagerRegKey, [&](HKEY, const QString &syncRootId) {
            if (!serverName.isEmpty()) {
                return;
            }
            const auto syncRootIdUserSyncRootsRegistryKey = QString::fromLatin1(syncRootManagerRegKey) + '\\'_L1 + syncRootId + R"(\UserSyncRoots\)"_L1;
            OCC::Utility::registryWalkValues(HKEY_LOCAL_MACHINE, syncRootIdUserSyncRootsRegistryKey, [&](const QString &userSyncRootName, bool *done) {
                const auto userSyncRootValue =
                    OCC::Utility::registryGetKeyValue(HKEY_LOCAL_MACHINE, syncRootIdUserSyncRootsRegistryKey, userSyncRootName).toString();
                if (isPathWithinSyncRoot(filePath, userSyncRootValue)) {
                    const auto syncRootIdSplit = syncRootId.split('!'_L1, Qt::SkipEmptyParts);
                    if (!syncRootIdSplit.isEmpty()) {
                        serverName = VfsShellExtensions::serverNameForApplicationName(syncRootIdSplit.first());
                        *done = true;
                    }
                }
            });
        });
    }
    return serverName;
}

QVariantMap sendIpcRequestAndReadReply(QLocalSocket &socket, const QVariantMap &message, int timeoutMs, qint64 maxReplyBytes)
{
    auto timer = QElapsedTimer{};
    timer.start();

    const auto remainingMs = [&timer, timeoutMs]() {
        return static_cast<int>(qMax<qint64>(0, timeoutMs - timer.elapsed()));
    };

    const auto payload = VfsShellExtensions::Protocol::createJsonMessage(message);
    if (socket.write(payload) != payload.size()) {
        socket.abort();
        return {};
    }

    while (socket.bytesToWrite() > 0) {
        const auto waitMs = remainingMs();
        if (waitMs <= 0 || !socket.waitForBytesWritten(waitMs)) {
            socket.abort();
            return {};
        }
    }

    auto responseBytes = QByteArray{};
    auto tryParseCompleteObject = [&responseBytes]() -> std::optional<QVariantMap> {
        if (responseBytes.isEmpty() || !responseBytes.endsWith('}')) {
            return std::nullopt;
        }
        auto parseError = QJsonParseError{};
        const auto doc = QJsonDocument::fromJson(responseBytes, &parseError);
        if (parseError.error == QJsonParseError::NoError && doc.isObject()) {
            return doc.toVariant().toMap();
        }
        return std::nullopt;
    };

    while (true) {
        if (socket.bytesAvailable() > 0) {
            responseBytes.append(socket.readAll());
            if (responseBytes.size() > maxReplyBytes) {
                socket.abort();
                return {};
            }
            if (auto parsed = tryParseCompleteObject(); parsed.has_value()) {
                return std::move(*parsed);
            }
        }

        if (socket.state() == QLocalSocket::UnconnectedState) {
            break;
        }

        const auto waitMs = remainingMs();
        if (waitMs <= 0) {
            socket.abort();
            return {};
        }

        if (!socket.waitForReadyRead(waitMs)) {
            if (socket.bytesAvailable() > 0) {
                responseBytes.append(socket.readAll());
                if (responseBytes.size() > maxReplyBytes) {
                    socket.abort();
                    return {};
                }
            }
            if (socket.error() == QLocalSocket::PeerClosedError || socket.state() == QLocalSocket::UnconnectedState) {
                break;
            }
            socket.abort();
            return {};
        }
    }

    if (auto parsed = tryParseCompleteObject(); parsed.has_value()) {
        return std::move(*parsed);
    }
    return {};
}

bool disconnectLocalSocket(QLocalSocket &socket, int timeoutMs)
{
    const auto isConnectedOrConnecting = socket.state() == QLocalSocket::ConnectedState || socket.state() == QLocalSocket::ConnectingState;
    if (!isConnectedOrConnecting) {
        return true;
    }

    socket.disconnectFromServer();
    if (socket.state() == QLocalSocket::UnconnectedState) {
        return true;
    }
    if (socket.waitForDisconnected(timeoutMs)) {
        return true;
    }

    socket.abort();
    return false;
}
}
