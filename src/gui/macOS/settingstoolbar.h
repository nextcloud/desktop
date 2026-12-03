/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QHash>
#include <QImage>
#include <QList>
#include <QObject>
#include <QPointer>
#include <QString>

#include <memory>

class QAction;
class QToolBar;
class QWidget;

namespace OCC::Mac
{

/**
 * @brief Shows the actions of a QToolBar as the native toolbar of a macOS Settings window.
 *
 * The NSToolbar uses the preference style and mirrors the visible actions of the source
 * toolbar in order: checkable actions become selectable items with the checked action
 * selected, other actions become buttons, and actions without text become spaces.
 * Clicking an item triggers its action. Changes of the actions' text, tooltip, icon,
 * enabled state, checked state and visibility are followed.
 * @ingroup gui
 */
class SettingsToolbar : public QObject
{
    Q_OBJECT

public:
    /** @brief What the native toolbar shows for one visible action. */
    struct Item {
        QString label;
        QString toolTip;
        /** SF Symbol name, empty when a custom image or the action's icon is shown. */
        QString symbolName;
        bool isSpace = false;
        bool selectable = false;
        bool selected = false;
        bool enabled = true;
    };

    /** @param source the toolbar whose actions are shown. @param window the top-level widget that gets the toolbar. */
    SettingsToolbar(QToolBar *source, QWidget *window);
    ~SettingsToolbar() override;

    /** @brief Returns the items for the source toolbar's currently visible actions. */
    [[nodiscard]] QList<Item> items() const;

    /** @brief Shows @p image, e.g. an account avatar, instead of the symbol of @p action. */
    void setItemImage(QAction *action, const QImage &image);

    /**
     * @brief Installs the toolbar on the window's NSWindow.
     *
     * Call it once the native window exists, e.g. from showEvent(); Qt may recreate the
     * NSWindow when a widget is shown. Does nothing on non-Cocoa platform plugins.
     */
    void attach();

    /** @brief Returns whether the window's NSWindow currently shows this toolbar. */
    [[nodiscard]] bool isAttached() const;

    /**
     * @brief Resizes the window so its content area is @p height tall, keeping its top edge in place.
     *
     * The resize is animated when @p animated is set, the toolbar is attached and the user
     * has not turned on "Reduce motion".
     */
    void resizeWindowContent(int height, bool animated);

    /** @brief Returns the SF Symbol name for the theme icon at @p iconPath, or an empty string if there is none. */
    [[nodiscard]] static QString symbolNameForIconPath(const QString &iconPath);

    /**
     * @brief Returns @p content laid out as a toolbar item image for a screen with @p devicePixelRatio.
     *
     * Preference toolbars scale every item image to fill a fixed square, but draw their SF Symbols
     * smaller than that. The result is that square with @p content scaled into its centre at the
     * size of the symbols, so e.g. an avatar is as large as the symbols next to it.
     * Returns a null image for a null @p content.
     */
    [[nodiscard]] static QImage itemImage(const QImage &content, qreal devicePixelRatio);

protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    struct Native;

    [[nodiscard]] QList<QAction *> visibleActions() const;
    void scheduleSync();
    void sync();
    void rebuildNativeToolbar();
    void updateNativeItems();
    void triggerItem(int index);

    std::unique_ptr<Native> _native;
    QPointer<QToolBar> _source;
    QPointer<QWidget> _window;
    QList<QPointer<QAction>> _shownActions;
    QHash<QAction *, QImage> _itemImages;
    bool _syncPending = false;
};

}
