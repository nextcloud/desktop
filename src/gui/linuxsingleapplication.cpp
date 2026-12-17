// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

#include "linuxsingleapplication.h"

#include <QDebug>
#include <QLocalSocket>
#include <kdsingleapplication_version.h>

#include <unistd.h>

using namespace Qt::StringLiterals;

namespace OCC
{

LinuxSingleApplication::LinuxSingleApplication(const QString &name, const QString &legacyName, const QString &socketApiPath)
#if KDSINGLEAPPLICATION_VERSION >= QT_VERSION_CHECK(1, 1, 0)
    : _commands(name + u".commands"_s, KDSingleApplication::Option::IncludeUsernameInSocketName)
#else
    : _commands(name + u".commands"_s)
#endif
{
    if (!_commands.isPrimaryInstance()) {
        return;
    }

    // KDAB 1.0 uses separate command sockets for each login session.
    _instanceGuard.setSocketOptions(QLocalServer::AbstractNamespaceOption);
    _instanceGuard.setMaxPendingConnections(0);
    if (!_instanceGuard.listen(u"nextcloud-instance-%1-%2"_s.arg(geteuid()).arg(name))) {
        if (_instanceGuard.serverError() != QAbstractSocket::AddressInUseError) {
            qWarning() << "Could not reserve desktop client socket:" << _instanceGuard.errorString();
        }
        return;
    }

    _legacy.emplace(legacyName);
    if (!_legacy->isPrimaryInstance()) {
        return;
    }

    // A package upgrade may also change KDAB's socket naming scheme.
    constexpr auto probeTimeoutMs = 5000;
    auto probe = QLocalSocket();
    probe.connectToServer(socketApiPath);
    if (probe.waitForConnected(probeTimeoutMs)) {
        _legacy.reset();
        return;
    }

    connect(&_commands, &KDSingleApplication::messageReceived, this, &LinuxSingleApplication::messageReceived);
    connect(&*_legacy, &KDSingleApplication::messageReceived, this, &LinuxSingleApplication::messageReceived);
}

bool LinuxSingleApplication::isPrimaryInstance() const
{
    return _legacy && _legacy->isPrimaryInstance();
}

bool LinuxSingleApplication::sendMessage(const QByteArray &message)
{
    if (!_commands.isPrimaryInstance()) {
        return _commands.sendMessage(message);
    }
    return _legacy && !_legacy->isPrimaryInstance() && _legacy->sendMessage(message);
}

}
