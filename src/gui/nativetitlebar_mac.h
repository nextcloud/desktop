/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>

class QApplication;
class QColor;
class QQuickWindow;
class QWindow;

namespace OCC::Mac
{

/** Applies the native macOS title bar to top-level Qt Quick windows and widget dialogs as they open. */
class NativeTitleBar final : public QObject
{
public:
    explicit NativeTitleBar(QApplication *application);

private:
    bool eventFilter(QObject *watched, QEvent *event) override;
    void quickWindowAppearanceChanged();
    static void styleQuickWindow(QQuickWindow *window);
    static void styleWindow(QWindow *window, bool hideTitleText, const QColor &backgroundColor);
};

}
