/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <KDSingleApplication>
#include <memory>

namespace OCC::Utility
{

/** Creates an application guard shared by the user's login sessions. */
[[nodiscard]] inline std::unique_ptr<KDSingleApplication> makeLinuxSingleApplication(const QString &name)
{
    return std::make_unique<KDSingleApplication>(name, KDSingleApplication::Option::IncludeUsernameInSocketName);
}

}
