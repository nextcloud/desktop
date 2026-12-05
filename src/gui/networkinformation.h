/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QNetworkInformation>

namespace OCC::NetworkInformation
{

/**
 * @brief Loads the platform's network information backend unless one is already loaded.
 *
 * Qt allows only one backend per process, so every user of QNetworkInformation shares it.
 * The native backend of the platform is preferred, then any backend that reports reachability,
 * then Qt's dummy backend, which reports nothing.
 *
 * @return the loaded backend, or nullptr if none could be loaded
 */
QNetworkInformation *loadBackend();

/// Returns whether the reported reachability warrants a connection retry.
bool isReachable(QNetworkInformation::Reachability reachability);
}
