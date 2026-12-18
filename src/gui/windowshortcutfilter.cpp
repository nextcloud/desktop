/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "windowshortcutfilter.h"

#include <QApplication>
#include <QKeyEvent>
#include <QWidget>
#include <QWindow>

namespace
{

/** Returns the visible, non-popup Qt Widgets window that receives a key event sent to @p receiver. */
QWidget *widgetWindowForReceiver(QObject *receiver)
{
    QWidget *window = nullptr;
    if (const auto *const widget = qobject_cast<QWidget *>(receiver)) {
        window = widget->window();
    } else if (const auto *const qwindow = qobject_cast<QWindow *>(receiver)) {
        // Key events reach a widget window's QWindow before its focus widget.
        auto *const activeWindow = QApplication::activeWindow();
        if (activeWindow && activeWindow->windowHandle() == qwindow) {
            window = activeWindow;
        }
    }

    if (!window || !window->isVisible() || window->windowType() == Qt::Popup) {
        return nullptr;
    }
    return window;
}

}

namespace OCC
{

bool WindowShortcutFilter::eventFilter(QObject *watched, QEvent *event)
{
    if (event->type() != QEvent::KeyPress) {
        return false;
    }

    const auto keyEvent = dynamic_cast<QKeyEvent *>(event);
    if (keyEvent->matches(QKeySequence::Preferences) && (watched->isWidgetType() || watched->isWindowType())) {
        Q_EMIT settingsRequested();
        return true;
    }

    if (keyEvent->matches(QKeySequence::Close)) {
        if (auto *const window = widgetWindowForReceiver(watched)) {
            window->close();
            return true;
        }
    }

    return false;
}

} // namespace OCC
