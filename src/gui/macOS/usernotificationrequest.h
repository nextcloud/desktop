/*
 * SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "usernotificationpresentation.h"

@class UNMutableNotificationContent;

namespace OCC::Mac::UserNotification
{

void addRequest(UNMutableNotificationContent *content, Kind kind, const GuiNotificationContext &context);

} // namespace OCC::Mac::UserNotification
