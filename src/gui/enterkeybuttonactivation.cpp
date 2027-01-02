/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "enterkeybuttonactivation.h"

#include <QKeyEvent>
#include <QQuickItem>
#include <QQuickWindow>

namespace
{

bool isPushButton(const QQuickItem *item)
{
    // QQuickAbstractButton is private API; its meta object and properties are not.
    return item && item->inherits("QQuickAbstractButton") && !item->inherits("QQuickMenuItem") && !item->property("checkable").toBool();
}

}

namespace OCC
{

EnterKeyButtonActivation::EnterKeyButtonActivation(QObject *parent)
    : QObject(parent)
{
}

bool EnterKeyButtonActivation::eventFilter(QObject *watched, QEvent *event)
{
    // Key events reach the window first and are then sent on to its focus item: handle them once, at the window.
    if (event->type() != QEvent::KeyPress) {
        return false;
    }
    const auto window = qobject_cast<QQuickWindow *>(watched);
    if (!window) {
        return false;
    }
    const auto keyEvent = static_cast<QKeyEvent *>(event);
    const auto isEnterKey = keyEvent->key() == Qt::Key_Return || keyEvent->key() == Qt::Key_Enter;
    if (!isEnterKey || (keyEvent->modifiers() & ~Qt::KeypadModifier) != Qt::NoModifier) {
        return false;
    }
    const auto button = window->activeFocusItem();
    if (!isPushButton(button)) {
        return false;
    }

    // A held key must not click repeatedly, but its repeats are still consumed.
    if (!keyEvent->isAutoRepeat()) {
        QMetaObject::invokeMethod(button, "click");
    }
    return true;
}

}
