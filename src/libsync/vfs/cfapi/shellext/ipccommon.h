/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>
#include <QVariantMap>

class QLocalSocket;

namespace VfsShellExtensions
{
QString findServerNameForPath(const QString &filePath);
bool isPathWithinSyncRoot(const QString &filePath, const QString &syncRootPath);
QVariantMap sendIpcRequestAndReadReply(QLocalSocket &socket, const QVariantMap &message, int timeoutMs, qint64 maxReplyBytes);
bool disconnectLocalSocket(QLocalSocket &socket, int timeoutMs);
}
