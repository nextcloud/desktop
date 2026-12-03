/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>

#ifdef __OBJC__
@class NSAppleEventDescriptor;
#endif

namespace OCC
{
namespace Mac
{

/**
 * @brief Describe who asked the application to quit, for the log.
 *
 * On macOS, QCoreApplication::quit() and quit Apple events sent by other processes
 * (log out, shut down, or system services that reclaim resources) all end in the same
 * NSApplication termination path. This inspects the Apple event AppKit is handling, so
 * it must be called synchronously while the QEvent::Quit is delivered.
 * @ingroup gui
 */
QString currentQuitRequestDescription();

#ifdef __OBJC__
/**
 * @brief Describe @p event: its sender process and quit reason if it is a quit Apple event.
 *
 * @param event  the Apple event being handled; nil or any other event means the quit
 *               was requested by the application itself.
 */
QString quitRequestDescription(NSAppleEventDescriptor *event);
#endif

} // namespace Mac
} // namespace OCC
