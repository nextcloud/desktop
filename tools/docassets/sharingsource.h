/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#pragma once

#include <QJsonDocument>
#include <QVariantMap>

namespace OCC::DocAssets
{
QVariantMap sharingSourceProperties(const QJsonDocument &response, QString *error);
}
