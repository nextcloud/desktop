/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#pragma once

#include <QtGlobal>

namespace OCC
{

struct FolderReportingState {
    bool inventoryKnown = false;
    quint64 lastSuccessfulFullSync = 0;

    bool operator==(const FolderReportingState &) const = default;
};

}
