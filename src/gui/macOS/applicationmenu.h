/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>
#include <QString>

#include <memory>

class QAction;
class QMenuBar;
class QTranslator;

namespace OCC::Mac
{

/**
 * @brief Adds "Settings…" with the ⌘, shortcut to the macOS application menu.
 *
 * Owns a menu bar without a parent, which Qt uses for every window of the application.
 * Its Settings action has QAction::PreferencesRole, so Qt places it in the application
 * menu. Qt names that item through the "MAC_APPLICATION_MENU" translation context;
 * an installed translator gives it the name macOS 13 and later use, "Settings…".
 * @ingroup gui
 */
class ApplicationMenu : public QObject
{
    Q_OBJECT

public:
    explicit ApplicationMenu(QObject *parent = nullptr);
    ~ApplicationMenu() override;

    /** @brief Returns the action that opens the Settings window. */
    [[nodiscard]] QAction *settingsAction() const;

    /** @brief Returns the name of the command that opens the Settings window on macOS. */
    [[nodiscard]] static QString settingsText();

Q_SIGNALS:
    /** @brief Emitted when the user chooses Settings… or presses ⌘,. */
    void settingsRequested();

private:
    std::unique_ptr<QTranslator> _translator;
    std::unique_ptr<QMenuBar> _menuBar;
    QAction *_settingsAction = nullptr;
};

}
