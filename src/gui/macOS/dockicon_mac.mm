/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "dockicon_mac.h"

#include <QApplication>
#include <QEvent>
#include <QWidget>
#include <QWindow>

#import <AppKit/NSApplication.h>

#include <algorithm>

static_assert(__has_feature(objc_arc), "dockicon_mac requires ARC.");

namespace
{

// Popups and frameless windows, such as the call notification, belong to the menu bar icon.
bool hasTitleBar(Qt::WindowFlags flags)
{
    const auto type = flags & Qt::WindowType_Mask;
    // QDialog::open() turns every dialog into a sheet, also one without a parent.
    return (type == Qt::Window || type == Qt::Dialog || type == Qt::Sheet) && !flags.testFlag(Qt::FramelessWindowHint);
}

bool isWindowOpen()
{
    const auto windows = QGuiApplication::topLevelWindows();
    // The QWindow of a native message box is never visible.
    const auto widgets = QApplication::topLevelWidgets();
    return std::ranges::any_of(windows,
                               [](const QWindow *window) {
                                   return window->isVisible() && hasTitleBar(window->flags());
                               })
        || std::ranges::any_of(widgets, [](const QWidget *widget) {
               return widget->isVisible() && hasTitleBar(widget->windowFlags());
           });
}

class DockIconFilter : public QObject
{
public:
    using QObject::QObject;

    bool eventFilter(QObject *watched, QEvent *event) override
    {
        const auto isWindow = watched->isWindowType() || (watched->isWidgetType() && static_cast<QWidget *>(watched)->isWindow());
        if (isWindow && (event->type() == QEvent::Show || event->type() == QEvent::Hide)) {
            const auto policy = isWindowOpen() ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
            if (NSApp.activationPolicy != policy) {
                [NSApp setActivationPolicy:policy];
            }
        }
        return QObject::eventFilter(watched, event);
    }
};

} // namespace

namespace OCC
{
namespace Mac
{

void showDockIconWhileWindowIsOpen(QCoreApplication *app)
{
    app->installEventFilter(new DockIconFilter{app});
}

} // namespace Mac
} // namespace OCC
