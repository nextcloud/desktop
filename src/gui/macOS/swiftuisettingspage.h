/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QHash>
#include <QPointer>
#include <QString>
#include <QVariant>
#include <QWidget>

#include <functional>
#include <memory>

Q_FORWARD_DECLARE_OBJC_CLASS(NCSettingsPageHost);

namespace OCC::Mac
{

/**
 * @brief Shows a settings page that is written in SwiftUI, as a QWidget.
 *
 * The page is a view of a C++ model object: every Q_PROPERTY of the model that has a notify
 * signal is mirrored into the Swift page model (NCSettingsPageModel) whenever it changes, and
 * the changes the user makes are written back to the property of the same name. The SwiftUI
 * view therefore never keeps state of its own, and the C++ model stays the only place that
 * implements the setting. Booleans, integers and strings are mirrored.
 *
 * The texts of the page come from Qt's translation system and are handed to the view by key.
 * @ingroup gui
 */
class SwiftUISettingsPage : public QWidget
{
    Q_OBJECT

public:
    /** @brief The SwiftUI views that can be shown. */
    enum class View {
        General,
    };

    /** @brief Writes a value the user chose for a property instead of setting the property. */
    using PropertyWriter = std::function<void(const QVariant &value)>;

    /**
     * @param view the SwiftUI view to show.
     * @param model the object whose properties the view shows; the page does not take ownership.
     * @param texts the translated texts of the view by key.
     */
    SwiftUISettingsPage(View view, QObject *model, const QHash<QString, QString> &texts, QWidget *parent = nullptr);
    ~SwiftUISettingsPage() override;

    [[nodiscard]] bool hasHeightForWidth() const override;
    [[nodiscard]] int heightForWidth(int width) const override;
    [[nodiscard]] QSize sizeHint() const override;

    /**
     * @brief Makes changes of the property @p name go to @p writer, e.g. to ask the user for
     * confirmation first or because the property is read-only.
     */
    void setPropertyWriter(const QString &name, const PropertyWriter &writer);

    /** @brief Shows an alert with an OK button over the page. */
    void presentAlert(const QString &title, const QString &text);

    /** @brief Asks a question over the page and calls @p onConfirm if the user picks @p confirmButton. */
    void presentConfirmation(const QString &title,
                             const QString &text,
                             const QString &confirmButton,
                             const QString &cancelButton,
                             const std::function<void()> &onConfirm);

    /** @brief The Swift object that hosts the view and holds the values it shows. */
    [[nodiscard]] NCSettingsPageHost *nativeHost() const;

private Q_SLOTS:
    void pushProperties();

private:
    void writeProperty(const QString &name, const QVariant &value);

    struct Native;
    std::unique_ptr<Native> _native;
    QPointer<QObject> _model;
    QHash<QString, PropertyWriter> _propertyWriters;
};

}
