/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "foregroundbackground_cocoa.h"
#include "foregroundbackground_interface.h"

#include <QApplication>
#include <QWidget>
#include <QWindow>

#include <algorithm>

static_assert(__has_feature(objc_arc), "foregroundbackground_mac requires ARC.");

bool ForegroundBackground::eventFilter(QObject *watched, QEvent *event)
{
    if (event->type() != QEvent::Show && event->type() != QEvent::Hide) {
        return false;
    }
    if (!watched->isWindowType()) {
        const auto *widget = qobject_cast<QWidget *>(watched);
        if (!widget || !widget->isWindow()) {
            return false;
        }
    }

    const auto countsForDock = [](Qt::WindowFlags flags) {
        const auto type = flags & Qt::WindowType_Mask;
        return (type == Qt::Window || type == Qt::Dialog || type == Qt::Sheet) && !flags.testFlag(Qt::FramelessWindowHint);
    };
    const auto visibleWindow = [countsForDock](const QWindow *window) {
        return window->isVisible() && countsForDock(window->flags());
    };
    // A native message box can have a visible widget but a hidden QWindow.
    const auto visibleWidget = [countsForDock](const QWidget *widget) {
        return widget->isVisible() && countsForDock(widget->windowFlags());
    };

    const auto foreground =
        std::ranges::any_of(QGuiApplication::topLevelWindows(), visibleWindow) || std::ranges::any_of(QApplication::topLevelWidgets(), visibleWidget);
    if (foreground == _foreground) {
        return false;
    }

    _foreground = foreground;
    if (foreground) {
        ToForeground();
    } else {
        ToBackground();
    }
    return false;
}

void ForegroundBackground::ToForeground()
{
    [CocoaProcessType ToForeground];
}

void ForegroundBackground::ToBackground()
{
    [CocoaProcessType ToBackground];
}
