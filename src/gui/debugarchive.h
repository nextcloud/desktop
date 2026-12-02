/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef DEBUGARCHIVE_H
#define DEBUGARCHIVE_H

#include <QWidget>

#include <functional>

namespace OCC {

using DebugArchiveLocationPicker = std::function<void(std::function<void(const QString &)>)>;

void pickDebugArchiveLocation(QWidget *parent, std::function<void(const QString &)> completion);
void createDebugArchive(QWidget *parent, DebugArchiveLocationPicker pickLocation);

} // namespace OCC

#endif // DEBUGARCHIVE_H
