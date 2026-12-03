/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "swiftuisettingspage.h"

#include <QLoggingCategory>
#include <QMetaProperty>
#include <QVBoxLayout>
#include <QWindow>
#include <QtMath>

#import <AppKit/AppKit.h>

#import "NextcloudSettingsUI-Swift.h"

static_assert(__has_feature(objc_arc), "SwiftUISettingsPage requires ARC.");

Q_LOGGING_CATEGORY(lcSwiftUISettingsPage, "nextcloud.gui.macos.swiftuisettingspage", QtInfoMsg)

namespace
{

/** Returns @p value as the Foundation object Swift sees, or nil for types that are not mirrored. */
id toNative(const QVariant &value)
{
    switch (value.typeId()) {
    case QMetaType::Bool:
        return @(value.toBool());
    case QMetaType::Int:
    case QMetaType::UInt:
    case QMetaType::LongLong:
    case QMetaType::ULongLong:
        return @(value.toLongLong());
    case QMetaType::QString:
        return value.toString().toNSString();
    default:
        return nil;
    }
}

QVariant fromNative(id value)
{
    if ([value isKindOfClass:NSNumber.class]) {
        const auto number = static_cast<NSNumber *>(value);
        if (CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID()) {
            return number.boolValue;
        }
        return number.longLongValue;
    }
    if ([value isKindOfClass:NSString.class]) {
        return QString::fromNSString(static_cast<NSString *>(value));
    }
    return {};
}

}

namespace OCC::Mac
{

struct SwiftUISettingsPage::Native {
    NCSettingsPageHost *host = nil;
};

SwiftUISettingsPage::SwiftUISettingsPage(View view, QObject *model, const QHash<QString, QString> &texts, QWidget *parent)
    : QWidget(parent)
    , _native(std::make_unique<Native>())
    , _model(model)
{
    Q_ASSERT(model);

    @autoreleasepool {
        auto *const nativeTexts = [NSMutableDictionary<NSString *, NSString *> dictionaryWithCapacity:texts.size()];
        for (auto it = texts.cbegin(); it != texts.cend(); ++it) {
            nativeTexts[it.key().toNSString()] = it.value().toNSString();
        }

        const auto page = QPointer<SwiftUISettingsPage>(this);
        auto *const pageModel = [[NCSettingsPageModel alloc] initWithTexts:nativeTexts
                                                              writeHandler:^(NSString *name, id value) {
                                                                  if (page) {
                                                                      page->writeProperty(QString::fromNSString(name), fromNative(value));
                                                                  }
                                                              }];
        switch (view) {
        case View::General:
            _native->host = [NCSettingsPageHost generalSettingsWithModel:pageModel];
            break;
        }
    }

    // Mirror every property that can change; constant ones are pushed once below.
    const auto metaObject = model->metaObject();
    const auto pushSlot = staticMetaObject.method(staticMetaObject.indexOfSlot("pushProperties()"));
    for (auto i = metaObject->propertyOffset(); i < metaObject->propertyCount(); ++i) {
        if (const auto property = metaObject->property(i); property.hasNotifySignal()) {
            connect(model, property.notifySignal(), this, pushSlot);
        }
    }
    pushProperties();

    // The window takes over the NSView; the container embeds it into this widget. Platform
    // plugins without foreign windows, e.g. "offscreen", cannot show the view.
    if (auto *const nativeWindow = QWindow::fromWinId(reinterpret_cast<WId>(_native->host.view))) {
        auto *const layout = new QVBoxLayout(this);
        layout->setContentsMargins({});
        layout->addWidget(QWidget::createWindowContainer(nativeWindow, this));
    }
}

SwiftUISettingsPage::~SwiftUISettingsPage() = default;

bool SwiftUISettingsPage::hasHeightForWidth() const
{
    return true;
}

int SwiftUISettingsPage::heightForWidth(int width) const
{
    return qCeil([_native->host heightForWidth:width]);
}

QSize SwiftUISettingsPage::sizeHint() const
{
    return {width(), heightForWidth(width())};
}

void SwiftUISettingsPage::setPropertyWriter(const QString &name, const PropertyWriter &writer)
{
    _propertyWriters.insert(name, writer);
}

void SwiftUISettingsPage::presentAlert(const QString &title, const QString &text)
{
    [_native->host.model presentAlertWithTitle:title.toNSString() message:text.toNSString()];
}

void SwiftUISettingsPage::presentConfirmation(const QString &title,
                                              const QString &text,
                                              const QString &confirmButton,
                                              const QString &cancelButton,
                                              const std::function<void()> &onConfirm)
{
    const auto page = QPointer<SwiftUISettingsPage>(this);
    [_native->host.model presentConfirmationWithTitle:title.toNSString()
                                              message:text.toNSString()
                                        confirmButton:confirmButton.toNSString()
                                         cancelButton:cancelButton.toNSString()
                                              confirm:^{
                                                  if (page) {
                                                      onConfirm();
                                                  }
                                              }];
}

NCSettingsPageHost *SwiftUISettingsPage::nativeHost() const
{
    return _native->host;
}

void SwiftUISettingsPage::pushProperties()
{
    if (!_model) {
        return;
    }

    const auto metaObject = _model->metaObject();
    auto *const pageModel = _native->host.model;
    for (auto i = metaObject->propertyOffset(); i < metaObject->propertyCount(); ++i) {
        const auto property = metaObject->property(i);
        if (const id value = toNative(property.read(_model))) {
            [pageModel setValue:value forProperty:@(property.name())];
        }
    }
    // Shown or hidden sections change the height of the page.
    updateGeometry();
}

void SwiftUISettingsPage::writeProperty(const QString &name, const QVariant &value)
{
    if (const auto writer = _propertyWriters.constFind(name); writer != _propertyWriters.cend()) {
        (*writer)(value);
        return;
    }
    if (!_model || !_model->setProperty(name.toUtf8().constData(), value)) {
        qCWarning(lcSwiftUISettingsPage) << "Could not write the settings property" << name;
    }
}

}
