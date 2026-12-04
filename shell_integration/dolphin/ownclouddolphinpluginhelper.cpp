/*
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ownclouddolphinpluginhelper.h"
#include <QFile>
#include <QStandardPaths>
#include <QtNetwork/QLocalSocket>
#include <algorithm>
#include <qcoreevent.h>
#include <utility>

OwncloudDolphinPluginHelper* OwncloudDolphinPluginHelper::instance()
{
    static OwncloudDolphinPluginHelper self;
    return &self;
}

OwncloudDolphinPluginHelper::OwncloudDolphinPluginHelper()
{
    connect(&_socket, &QLocalSocket::connected, this, &OwncloudDolphinPluginHelper::slotConnected);
    connect(&_socket, &QLocalSocket::disconnected, this, &OwncloudDolphinPluginHelper::slotDisconnected);
    connect(&_socket, &QLocalSocket::readyRead, this, &OwncloudDolphinPluginHelper::slotReadyRead);
    _connectTimer.start(45 * 1000, Qt::VeryCoarseTimer, this);
    tryConnect();
}

OwncloudDolphinPluginHelper::~OwncloudDolphinPluginHelper()
{
    // The socket can emit disconnected after the other members have been destroyed.
    disconnect(&_socket, nullptr, this, nullptr);
}

void OwncloudDolphinPluginHelper::timerEvent(QTimerEvent *e)
{
    if (e->timerId() == _connectTimer.timerId()) {
        tryConnect();
        return;
    }
    QObject::timerEvent(e);
}

bool OwncloudDolphinPluginHelper::isConnected() const
{
    return _socket.state() == QLocalSocket::ConnectedState;
}

bool OwncloudDolphinPluginHelper::isRegisteredPath(const QString &path) const
{
    const auto containsPath = [&path](const QString &root) {
        return isPathInRoot(path, root);
    };
    return std::any_of(_paths.cbegin(), _paths.cend(), containsPath);
}

bool OwncloudDolphinPluginHelper::isPathInRoot(const QString &path, const QString &root)
{
    const auto separator = QLatin1Char('/');
    return path == root || path.startsWith(root.endsWith(separator) ? root : root + separator);
}

void OwncloudDolphinPluginHelper::sendCommand(const char* data)
{
    _socket.write(data);
    _socket.flush();
}

void OwncloudDolphinPluginHelper::slotConnected()
{
    sendCommand("VERSION:\n");
    sendCommand("GET_STRINGS:\n");
}

void OwncloudDolphinPluginHelper::slotDisconnected()
{
    _line.clear();
    _strings.clear();
    _version.clear();
    const auto registeredPaths = std::exchange(_paths, {});
    for (const auto &path : registeredPaths) {
        Q_EMIT pathRegistrationChanged(path, false);
    }
}

void OwncloudDolphinPluginHelper::tryConnect()
{
    if (_socket.state() != QLocalSocket::UnconnectedState) {
        return;
    }
    
    QString socketPath = QStandardPaths::locate(QStandardPaths::RuntimeLocation,
                                                QStringLiteral(APPLICATION_SHORTNAME),
                                                QStandardPaths::LocateDirectory);
    if (socketPath.isEmpty()) {
        return;
    }

    _socket.connectToServer(socketPath + QLatin1String("/socket"));
}

void OwncloudDolphinPluginHelper::slotReadyRead()
{
    while (_socket.bytesAvailable()) {
        _line += _socket.readLine();
        if (!_line.endsWith("\n")) {
            continue;
        }
        QByteArray line;
        qSwap(line, _line);
        line.chop(1);
        if (line.isEmpty()) {
            continue;
        }

        const auto registerPath = line.startsWith("REGISTER_PATH:");
        if (registerPath || line.startsWith("UNREGISTER_PATH:")) {
            const auto path = QString::fromUtf8(line.mid(line.indexOf(':') + 1));
            if (path.isEmpty()) {
                continue;
            }
            if (registerPath) {
                if (_paths.contains(path)) {
                    continue;
                }
                _paths.insert(path);
            } else if (!_paths.remove(path)) {
                continue;
            }
            Q_EMIT pathRegistrationChanged(path, registerPath);
            continue;
        } else if (line.startsWith("STRING:")) {
            auto args = QString::fromUtf8(line).split(QLatin1Char(':'));
            if (args.size() >= 3) {
                _strings[args[1]] = args.mid(2).join(QLatin1Char(':'));
            }
            continue;
        } else if (line.startsWith("VERSION:")) {
            auto args = line.split(':');
            auto version = args.value(2);
            _version = version;
            if (!version.startsWith("1.")) {
                // Incompatible version, disconnect forever
                _connectTimer.stop();
                _socket.disconnectFromServer();
                return;
            }
        }
        Q_EMIT commandRecieved(line);
    }
}
