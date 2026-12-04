/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QCoreApplication>
#include <QString>

namespace OCC
{

[[nodiscard]] inline QString friendlyOcsError(int statusCode, const QString &message, const QString &fallback = {})
{
    if (statusCode == 404) {
        return QCoreApplication::translate("SharingController",
            "This file or folder no longer exists on the server. It may have been deleted or moved.");
    }
    if (statusCode >= 500) {
        return QCoreApplication::translate("SharingController",
            "The server ran into a problem while sharing. Please try again later. If the problem continues, contact your server administrator.");
    }
    return message.isEmpty() ? fallback : message;
}

} // namespace OCC
