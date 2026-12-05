/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "settingstoolbar.h"

#include <QAction>
#include <QGuiApplication>
#include <QIcon>
#include <QPainter>
#include <QToolBar>
#include <QWidget>
#include <QWindow>

#import <AppKit/AppKit.h>

static_assert(__has_feature(objc_arc), "settingstoolbar_mac requires ARC.");

using namespace Qt::StringLiterals;

namespace {

constexpr auto toolbarIdentifier = @"com.nextcloud.desktopclient.settings";
// Preference toolbars scale item images to fill a square of itemImagePointSize points,
// but draw their SF Symbols itemSymbolPointSize points tall.
constexpr qreal itemImagePointSize = 32.0;
constexpr qreal itemSymbolPointSize = 20.0;

NSString *itemIdentifier(int index)
{
    return [NSString stringWithFormat:@"item.%d", index];
}

NSImage *nsImageFromQImage(const QImage &image)
{
    if (image.isNull()) {
        return nil;
    }
    const auto cgImage = image.toCGImage();
    if (!cgImage) {
        return nil;
    }
    const auto pointSize = image.deviceIndependentSize();
    auto *const nsImage = [[NSImage alloc] initWithCGImage:cgImage size:NSMakeSize(pointSize.width(), pointSize.height())];
    CGImageRelease(cgImage);
    return nsImage;
}

}

@interface NCSettingsToolbarDelegate : NSObject <NSToolbarDelegate>
@property (nonatomic, copy) NSArray<NSToolbarItemIdentifier> *identifiers;
@property (nonatomic, copy) NSArray<NSToolbarItemIdentifier> *selectableIdentifiers;
@property (nonatomic, strong) NSMutableDictionary<NSToolbarItemIdentifier, NSToolbarItem *> *items;
@property (nonatomic, copy) void (^onItemClicked)(NSInteger index);
- (void)itemClicked:(NSToolbarItem *)sender;
@end

@implementation NCSettingsToolbarDelegate

- (instancetype)init
{
    self = [super init];
    if (self) {
        _identifiers = @[];
        _selectableIdentifiers = @[];
        _items = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar
{
    Q_UNUSED(toolbar)
    return self.identifiers;
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar
{
    Q_UNUSED(toolbar)
    return self.identifiers;
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarSelectableItemIdentifiers:(NSToolbar *)toolbar
{
    Q_UNUSED(toolbar)
    return self.selectableIdentifiers;
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar
        itemForItemIdentifier:(NSToolbarItemIdentifier)identifier
    willBeInsertedIntoToolbar:(BOOL)flag
{
    Q_UNUSED(toolbar)
    Q_UNUSED(flag)
    return self.items[identifier];
}

- (void)itemClicked:(NSToolbarItem *)sender
{
    if (self.onItemClicked) {
        self.onItemClicked(sender.tag);
    }
}

@end

namespace OCC::Mac {

struct SettingsToolbar::Native {
    NCSettingsToolbarDelegate *delegate = nil;
    NSToolbar *toolbar = nil;
    __weak NSWindow *window = nil;
};

SettingsToolbar::SettingsToolbar(QToolBar *source, QWidget *window)
    : QObject(window)
    , _native(std::make_unique<Native>())
    , _source(source)
    , _window(window)
{
    _native->delegate = [[NCSettingsToolbarDelegate alloc] init];
    _native->delegate.onItemClicked = ^(NSInteger index) {
        triggerItem(static_cast<int>(index));
    };
    if (_source) {
        _source->installEventFilter(this);
    }
}

SettingsToolbar::~SettingsToolbar()
{
    _native->delegate.onItemClicked = nil;
    NSWindow *const window = _native->window;
    if (window && _native->toolbar && window.toolbar == _native->toolbar) {
        window.toolbar = nil;
    }
}

QString SettingsToolbar::symbolNameForIconPath(const QString &iconPath)
{
    static const QHash<QString, QString> symbolNames = {
        {u":/client/theme/account.svg"_s, u"person.crop.circle"_s},
        {u":/client/theme/add.svg"_s, u"plus.circle"_s},
        {u":/client/theme/settings.svg"_s, u"gearshape"_s},
        {u":/client/theme/advanced.svg"_s, u"gearshape.2"_s},
        {u":/client/theme/info.svg"_s, u"info.circle"_s},
    };
    return symbolNames.value(iconPath);
}

QImage SettingsToolbar::itemImage(const QImage &content, qreal devicePixelRatio)
{
    if (content.isNull() || devicePixelRatio <= 0) {
        return {};
    }

    const auto imagePixels = qRound(itemImagePointSize * devicePixelRatio);
    const auto symbolPixels = qRound(itemSymbolPointSize * devicePixelRatio);
    auto image = QImage(imagePixels, imagePixels, QImage::Format_ARGB32_Premultiplied);
    image.fill(Qt::transparent);

    auto contentRect = QRect(QPoint(), content.size().scaled(symbolPixels, symbolPixels, Qt::KeepAspectRatio));
    contentRect.moveCenter(image.rect().center());
    QPainter painter(&image);
    painter.setRenderHint(QPainter::SmoothPixmapTransform);
    painter.drawImage(contentRect, content);
    painter.end();

    image.setDevicePixelRatio(devicePixelRatio);
    return image;
}

QList<QAction *> SettingsToolbar::visibleActions() const
{
    QList<QAction *> actions;
    if (!_source) {
        return actions;
    }
    const auto sourceActions = _source->actions();
    for (auto *const action : sourceActions) {
        if (action->isVisible()) {
            actions.append(action);
        }
    }
    return actions;
}

QList<SettingsToolbar::Item> SettingsToolbar::items() const
{
    QList<Item> result;
    const auto actions = visibleActions();
    for (auto *const action : actions) {
        auto item = Item{};
        item.isSpace = action->text().isEmpty();
        if (!item.isSpace) {
            item.label = action->text();
            item.toolTip = action->toolTip();
            item.selectable = action->isCheckable();
            item.selected = action->isCheckable() && action->isChecked();
            item.enabled = action->isEnabled();
            if (!_itemImages.contains(action)) {
                item.symbolName = symbolNameForIconPath(action->property("iconPath").toString());
            }
        }
        result.append(item);
    }
    return result;
}

void SettingsToolbar::setItemImage(QAction *action, const QImage &image)
{
    if (!action) {
        return;
    }
    if (image.isNull()) {
        _itemImages.remove(action);
    } else {
        _itemImages.insert(action, image);
    }
    scheduleSync();
}

bool SettingsToolbar::eventFilter(QObject *watched, QEvent *event)
{
    if (watched == _source) {
        switch (event->type()) {
        case QEvent::ActionAdded:
        case QEvent::ActionChanged:
        case QEvent::ActionRemoved:
            scheduleSync();
            break;
        default:
            break;
        }
    }
    return QObject::eventFilter(watched, event);
}

void SettingsToolbar::scheduleSync()
{
    if (_syncPending) {
        return;
    }
    _syncPending = true;
    QMetaObject::invokeMethod(this, &SettingsToolbar::sync, Qt::QueuedConnection);
}

void SettingsToolbar::sync()
{
    _syncPending = false;

    const auto actions = visibleActions();
    for (auto it = _itemImages.begin(); it != _itemImages.end();) {
        if (_source && _source->actions().contains(it.key())) {
            ++it;
        } else {
            it = _itemImages.erase(it);
        }
    }

    if (!_native->toolbar) {
        return;
    }

    auto structureChanged = actions.size() != _shownActions.size();
    for (auto i = 0; !structureChanged && i < actions.size(); ++i) {
        const auto shownAsSpace = _native->delegate.items[itemIdentifier(i)] == nil;
        structureChanged = actions.at(i) != _shownActions.at(i) || actions.at(i)->text().isEmpty() != shownAsSpace;
    }

    if (structureChanged) {
        rebuildNativeToolbar();
    } else {
        updateNativeItems();
    }
}

void SettingsToolbar::rebuildNativeToolbar()
{
    NSWindow *const window = _native->window;
    if (!window) {
        return;
    }

    const auto actions = visibleActions();
    _shownActions.clear();
    for (auto *const action : actions) {
        _shownActions.append(action);
    }

    auto *const identifiers = [NSMutableArray<NSToolbarItemIdentifier> array];
    auto *const selectableIdentifiers = [NSMutableArray<NSToolbarItemIdentifier> array];
    [_native->delegate.items removeAllObjects];
    const auto toolbarItems = items();
    for (auto i = 0; i < toolbarItems.size(); ++i) {
        if (toolbarItems.at(i).isSpace) {
            [identifiers addObject:NSToolbarSpaceItemIdentifier];
            continue;
        }
        NSToolbarItemIdentifier const identifier = itemIdentifier(i);
        auto *const item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
        item.target = _native->delegate;
        item.action = @selector(itemClicked:);
        item.tag = i;
        item.autovalidates = NO;
        // Buttons look like the selectable items instead of getting a bezel.
        item.bordered = NO;
        _native->delegate.items[identifier] = item;
        [identifiers addObject:identifier];
        if (toolbarItems.at(i).selectable) {
            [selectableIdentifiers addObject:identifier];
        }
    }
    _native->delegate.identifiers = identifiers;
    _native->delegate.selectableIdentifiers = selectableIdentifiers;

    // A toolbar's item identifiers are fixed once it is shown, so a changed set of
    // actions gets a new toolbar.
    auto *const toolbar = [[NSToolbar alloc] initWithIdentifier:toolbarIdentifier];
    toolbar.delegate = _native->delegate;
    toolbar.displayMode = NSToolbarDisplayModeIconAndLabel;
    toolbar.allowsUserCustomization = NO;
    _native->toolbar = toolbar;
    window.toolbar = toolbar;

    updateNativeItems();
}

void SettingsToolbar::updateNativeItems()
{
    NSToolbar *const toolbar = _native->toolbar;
    if (!toolbar) {
        return;
    }

    const auto toolbarItems = items();
    NSToolbarItemIdentifier selectedIdentifier = nil;
    for (auto i = 0; i < toolbarItems.size() && i < _shownActions.size(); ++i) {
        const auto &toolbarItem = toolbarItems.at(i);
        NSToolbarItem *const item = _native->delegate.items[itemIdentifier(i)];
        auto *const action = _shownActions.at(i).data();
        if (!item || !action) {
            continue;
        }

        NSString *const label = toolbarItem.label.toNSString();
        item.label = label;
        item.paletteLabel = label;
        item.toolTip = toolbarItem.toolTip.isEmpty() ? nil : toolbarItem.toolTip.toNSString();
        item.enabled = toolbarItem.enabled;

        NSImage *image = nil;
        if (!toolbarItem.symbolName.isEmpty()) {
            image = [NSImage imageWithSystemSymbolName:toolbarItem.symbolName.toNSString() accessibilityDescription:label];
        }
        if (!image) {
            const auto devicePixelRatio = _window ? _window->devicePixelRatioF() : 1.0;
            auto content = _itemImages.value(action);
            if (content.isNull()) {
                content = action->icon().pixmap(QSizeF(itemSymbolPointSize, itemSymbolPointSize).toSize(), devicePixelRatio).toImage();
            }
            image = nsImageFromQImage(itemImage(content, devicePixelRatio));
            image.accessibilityDescription = label;
        }
        item.image = image;

        if (toolbarItem.selected) {
            selectedIdentifier = item.itemIdentifier;
        }
    }
    toolbar.selectedItemIdentifier = selectedIdentifier;
}

void SettingsToolbar::attach()
{
    if (!_window || QGuiApplication::platformName() != "cocoa"_L1) {
        return;
    }
    auto *const handle = _window->windowHandle();
    if (!handle || !handle->winId()) {
        return;
    }
    auto *const view = (__bridge NSView *)reinterpret_cast<void *>(handle->winId());
    NSWindow *const window = view.window;
    if (!window) {
        return;
    }

    window.toolbarStyle = NSWindowToolbarStylePreference;
    window.titleVisibility = NSWindowTitleVisible;
    window.titlebarAppearsTransparent = NO;
    window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleAutomatic;

    if (_native->window == window && window.toolbar == _native->toolbar && _native->toolbar) {
        return;
    }
    _native->window = window;
    rebuildNativeToolbar();
}

bool SettingsToolbar::isAttached() const
{
    NSWindow *const window = _native->window;
    return window && _native->toolbar && window.toolbar == _native->toolbar;
}

void SettingsToolbar::resizeWindowContent(int height, bool animated)
{
    if (!_window) {
        return;
    }

    NSWindow *const window = _native->window;
    if (!isAttached()) {
        _window->resize(_window->width(), height);
        return;
    }

    const auto currentFrame = window.frame;
    const auto contentRect = [window contentRectForFrameRect:currentFrame];
    auto frame = [window frameRectForContentRect:NSMakeRect(contentRect.origin.x, contentRect.origin.y, contentRect.size.width, height)];
    // AppKit's origin is the bottom-left corner: move it so the top edge stays put.
    frame.origin.y = NSMaxY(currentFrame) - frame.size.height;
    if (window.screen) {
        frame = [window constrainFrameRect:frame toScreen:window.screen];
    }
    if (NSEqualRects(frame, currentFrame)) {
        return;
    }

    const auto reduceMotion = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    if (animated && window.visible && !reduceMotion) {
        [window.animator setFrame:frame display:YES];
    } else {
        [window setFrame:frame display:YES];
    }
}

void SettingsToolbar::triggerItem(int index)
{
    if (index < 0 || index >= _shownActions.size()) {
        return;
    }
    if (auto *const action = _shownActions.at(index).data()) {
        action->trigger();
    }
}

}
