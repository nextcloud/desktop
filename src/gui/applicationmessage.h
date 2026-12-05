/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QByteArray>
#include <QString>

namespace OCC::ApplicationMessage
{

inline QByteArray encode(const QString &message)
{
    return message.toUtf8();
}

inline QString decode(const QByteArray &message)
{
    return QString::fromUtf8(message);
}

}
