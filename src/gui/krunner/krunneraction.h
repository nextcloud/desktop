/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>

namespace OCC
{

/**
 * @brief A secondary action offered for every match by the org.kde.krunner1 Actions method.
 *
 * The member order matches the D-Bus structure "(sss)".
 */
struct KRunnerAction {
    QString id;
    QString text;
    /** @brief Freedesktop icon name. */
    QString iconName;
};

}
