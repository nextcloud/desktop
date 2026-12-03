/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QCoreApplication>
#include <QList>
#include <QString>
#include <QStringList>

namespace OCC
{

/**
 * @brief The user interface languages the client can be switched to.
 *
 * A language is identified by the code used in its client_<code>.qm catalog file,
 * which is also the value stored with ConfigFile::setLanguage().
 * @ingroup gui
 */
class UiLanguages
{
    Q_DECLARE_TR_FUNCTIONS(OCC::UiLanguages)

public:
    struct Entry {
        /// Empty for the system default.
        QString code;
        QString displayName;
    };

    /// Directory containing the client_<code>.qm catalogs of this installation.
    [[nodiscard]] static QString translationsPath();

    /**
     * @brief Codes of the client catalogs in @p directory, plus English.
     *
     * English is the source language and can be selected without a catalog.
     */
    [[nodiscard]] static QStringList availableCodes(const QString &directory);

    /**
     * @brief Selectable entries for @p codes.
     *
     * The system default comes first, followed by one entry per distinct non-empty code,
     * sorted by display name. A code QLocale does not know is shown as is.
     */
    [[nodiscard]] static QList<Entry> entries(const QStringList &codes);
};

} // namespace OCC
