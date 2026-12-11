/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "nativetitlebar_mac.h"

#include <QApplication>
#include <QDialog>
#include <QEvent>
#include <QQuickWindow>
#include <QTimer>
#include <QWindow>

#import <AppKit/AppKit.h>

static_assert(__has_feature(objc_arc), "nativetitlebar_mac requires ARC.");

using namespace Qt::StringLiterals;

namespace OCC::Mac
{

NativeTitleBar::NativeTitleBar(QApplication *application)
    : QObject(application)
{
    if (application->platformName() == "cocoa"_L1) {
        application->installEventFilter(this);
    }
}

bool NativeTitleBar::eventFilter(QObject *watched, QEvent *event)
{
    switch (event->type()) {
    case QEvent::Show:
    case QEvent::PaletteChange:
    case QEvent::ApplicationPaletteChange:
    case QEvent::StyleChange:
    case QEvent::ThemeChange:
        break;
    default:
        return false;
    }

    // Let Qt finish showing the window or applying the new appearance before styling its native handle.
    if (auto *window = qobject_cast<QQuickWindow *>(watched); window && window->isTopLevel() && window->isVisible()
        && (window->type() == Qt::Window || window->type() == Qt::Dialog || window->type() == Qt::Sheet)
        && !window->flags().testFlag(Qt::FramelessWindowHint)) {
        connect(window, &QQuickWindow::colorChanged, this, &NativeTitleBar::quickWindowAppearanceChanged, Qt::UniqueConnection);
        connect(window, &QWindow::windowTitleChanged, this, &NativeTitleBar::quickWindowAppearanceChanged, Qt::UniqueConnection);
        QTimer::singleShot(0, window, [window] {
            styleQuickWindow(window);
        });
    } else if (auto *dialog = qobject_cast<QDialog *>(watched); dialog && dialog->isWindow() && dialog->isVisible()) {
        QTimer::singleShot(0, dialog, [dialog] {
            if (dialog->isVisible()) {
                styleWindow(dialog->windowHandle(), false, dialog->palette().color(QPalette::Window));
            }
        });
    }
    return false;
}

void NativeTitleBar::quickWindowAppearanceChanged()
{
    styleQuickWindow(qobject_cast<QQuickWindow *>(sender()));
}

void NativeTitleBar::styleQuickWindow(QQuickWindow *window)
{
    if (window && window->isVisible()) {
        styleWindow(window, window->title().isEmpty(), window->color());
    }
}

void NativeTitleBar::styleWindow(QWindow *window, bool hideTitleText, const QColor &backgroundColor)
{
    if (!window || !window->handle()) {
        return;
    }

    const auto viewId = window->winId();
    if (!viewId) {
        return;
    }

    auto *const view = (__bridge NSView *)reinterpret_cast<void *>(viewId);
    NSWindow *const nsWindow = view.window;
    if (!(nsWindow.styleMask & NSWindowStyleMaskTitled)) {
        return;
    }

    nsWindow.titlebarAppearsTransparent = YES;
    nsWindow.titleVisibility = hideTitleText ? NSWindowTitleHidden : NSWindowTitleVisible;
    nsWindow.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;

    // Interpret the content colour in the display's colour space rather than sRGB: Qt composites
    // the content without colour management, so an sRGB NSColor would be re-mapped through the
    // display profile and drift from the body on wide-gamut screens.
    if (backgroundColor.isValid()) {
        NSColorSpace *const colorSpace = nsWindow.screen.colorSpace ?: NSColorSpace.sRGBColorSpace;
        const CGFloat components[] = {
            static_cast<CGFloat>(backgroundColor.redF()),
            static_cast<CGFloat>(backgroundColor.greenF()),
            static_cast<CGFloat>(backgroundColor.blueF()),
            static_cast<CGFloat>(backgroundColor.alphaF()),
        };
        nsWindow.backgroundColor = [NSColor colorWithColorSpace:colorSpace components:components count:4];
    }
}

}
