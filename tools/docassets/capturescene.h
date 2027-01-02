/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once
#include <QObject>
#include <QVariantMap>
#include <functional>

namespace OCC::DocAssets
{
class CaptureScene : public QObject
{
public:
    QVariantMap properties;
    bool expectsPopup = false;
    std::function<bool(QString *)> ready;
    std::function<void()> activate;
};
}
