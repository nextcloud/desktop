/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

class QCoreApplication;

namespace OCC
{
namespace Mac
{

/**
 * @brief Show the Dock icon and the menu bar of the client while at least one of its windows is open.
 *
 * Otherwise the client is only present as a menu bar icon.
 *
 * @param app  the application; the event filter is installed on it and parented to it.
 * @ingroup gui
 */
void showDockIconWhileWindowIsOpen(QCoreApplication *app);

} // namespace Mac
} // namespace OCC
