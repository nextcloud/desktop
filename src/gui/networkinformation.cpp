/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "networkinformation.h"

#include <QLoggingCategory>

namespace OCC::NetworkInformation
{

Q_LOGGING_CATEGORY(lcNetworkInformation, "nextcloud.gui.networkinformation", QtInfoMsg)

QNetworkInformation *loadBackend()
{
    // Fails when a different backend is already loaded; instance() returns that one then.
    QNetworkInformation::loadDefaultBackend();

    const auto networkInformation = QNetworkInformation::instance();
    if (!networkInformation) {
        qCWarning(lcNetworkInformation) << "No network information backend could be loaded, available backends:" << QNetworkInformation::availableBackends();
        return nullptr;
    }

    qCInfo(lcNetworkInformation) << "Using network information backend" << networkInformation->backendName() << "with features"
                                 << networkInformation->supportedFeatures();
    return networkInformation;
}

bool isReachable(QNetworkInformation::Reachability reachability)
{
    using Reachability = QNetworkInformation::Reachability;
    return reachability == Reachability::Local || reachability == Reachability::Site || reachability == Reachability::Online;
}
}
