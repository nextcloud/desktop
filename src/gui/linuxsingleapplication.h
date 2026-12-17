// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <KDSingleApplication>
#include <QLocalServer>

#include <optional>

namespace OCC
{

// The per-user socket spans login sessions. Older clients only know the session guard.
class LinuxSingleApplication final : public QObject
{
    Q_OBJECT

public:
    LinuxSingleApplication(const QString &name, const QString &legacyName, const QString &socketApiPath, const QString &configDirectory);

    [[nodiscard]] bool isPrimaryInstance() const;
    bool sendMessage(const QByteArray &message);

Q_SIGNALS:
    void messageReceived(const QByteArray &message);

private:
    [[nodiscard]] static QString commandNameForProfile(const QString &name, const QString &configDirectory);

    QLocalServer _instanceGuard;
    KDSingleApplication _commands;
    std::optional<KDSingleApplication> _legacy;
};
}
