// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

#include "linuxsingleapplication.h"

#include <QCryptographicHash>
#include <QDebug>
#include <QDir>
#include <QLocalSocket>
#include <kdsingleapplication_version.h>

#include <unistd.h>

using namespace Qt::StringLiterals;

namespace OCC
{

static constexpr auto showDialog = "MSG_SHOWMAINDIALOG";

QString LinuxSingleApplication::commandNameForProfile(const QString &name, const QString &configDirectory)
{
    const auto directory = QDir(configDirectory);
    const auto canonical = directory.canonicalPath();
    const auto path = canonical.isEmpty() ? directory.absolutePath() : canonical;

    // Keep KDAB's socket name short even for deeply nested profiles.
    constexpr auto digestBytes = 12;
    const auto identity = QByteArray(name.toUtf8() + '\0' + path.toUtf8());
    const auto digest = QCryptographicHash::hash(identity, QCryptographicHash::Sha256);
    return QString::fromLatin1(digest.first(digestBytes).toHex());
}

LinuxSingleApplication::LinuxSingleApplication(const QString &name, const QString &legacyName, const QString &socketApiPath, const QString &configDirectory)
#if KDSINGLEAPPLICATION_VERSION >= QT_VERSION_CHECK(1, 1, 0)
    : _commands(commandNameForProfile(name, configDirectory), KDSingleApplication::Option::IncludeUsernameInSocketName)
#else
    : _commands(commandNameForProfile(name, configDirectory))
#endif
{
    if (!_commands.isPrimaryInstance()) {
        return;
    }

    // Different profiles and, on KDAB 1.0, different sessions have separate command sockets.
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
    // Legacy messages carry no profile identity. Only window activation is safe.
    connect(&*_legacy, &KDSingleApplication::messageReceived, this, [this](const QByteArray &message) {
        if (message == showDialog) {
            Q_EMIT messageReceived(message);
        }
    });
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
    return message == showDialog && _legacy && !_legacy->isPrimaryInstance() && _legacy->sendMessage(message);
}

}
