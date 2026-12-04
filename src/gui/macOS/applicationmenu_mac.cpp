/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "applicationmenu.h"

#include <QAction>
#include <QCoreApplication>
#include <QKeySequence>
#include <QMenu>
#include <QMenuBar>
#include <QTranslator>

namespace
{

// Source text and contexts Qt uses for the application menu's preferences item.
constexpr auto qtPreferencesItemText = "Preferences...";
constexpr auto qtApplicationMenuContext = "MAC_APPLICATION_MENU";
constexpr auto qtMenuBarContext = "QMenuBar";

/** Names Qt's preferences item in the application menu like the Settings action. */
class SettingsItemTranslator : public QTranslator
{
public:
    using QTranslator::QTranslator;

    [[nodiscard]] QString translate(const char *context, const char *sourceText, const char *disambiguation, int n) const override
    {
        Q_UNUSED(disambiguation)
        Q_UNUSED(n)
        const auto isApplicationMenuContext = qstrcmp(context, qtApplicationMenuContext) == 0 || qstrcmp(context, qtMenuBarContext) == 0;
        if (isApplicationMenuContext && qstrcmp(sourceText, qtPreferencesItemText) == 0) {
            return OCC::Mac::ApplicationMenu::settingsText();
        }
        return {};
    }

    [[nodiscard]] bool isEmpty() const override
    {
        return false;
    }
};

}

namespace OCC::Mac
{

ApplicationMenu::ApplicationMenu(QObject *parent)
    : QObject(parent)
    , _translator(std::make_unique<SettingsItemTranslator>())
    , _menuBar(std::make_unique<QMenuBar>())
{
    QCoreApplication::installTranslator(_translator.get());

    // Qt moves the action into the application menu, so this menu itself stays empty.
    auto *const menu = _menuBar->addMenu(QString{});
    _settingsAction = menu->addAction(settingsText());
    _settingsAction->setMenuRole(QAction::PreferencesRole);
    // ⌘, (Qt::CTRL is the Command key on macOS); QKeySequence::Preferences is empty
    // on platform plugins other than Cocoa.
    _settingsAction->setShortcut(QKeySequence(Qt::CTRL | Qt::Key_Comma));
    connect(_settingsAction, &QAction::triggered, this, &ApplicationMenu::settingsRequested);
}

ApplicationMenu::~ApplicationMenu()
{
    QCoreApplication::removeTranslator(_translator.get());
}

QAction *ApplicationMenu::settingsAction() const
{
    return _settingsAction;
}

QString ApplicationMenu::settingsText()
{
    //: Menu command that opens the Settings window on macOS, following the macOS naming.
    return tr("Settings…");
}

}
