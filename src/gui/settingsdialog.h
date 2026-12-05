/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2013 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef SETTINGSDIALOG_H
#define SETTINGSDIALOG_H

#include <QDialog>
#include <QStyledItemDelegate>

#include "progressdispatcher.h"
#include "owncloudgui.h"

class QAction;
class QActionGroup;
class QToolBar;
class QStackedWidget;
class QStandardItemModel;
class QResizeEvent;

namespace OCC {

class AccountState;
class AccountSettings;
class Application;
class FolderMan;
class ownCloudGui;

namespace Mac
{
class SettingsToolbar;
}

/**
 * @brief The SettingsDialog class
 * @ingroup gui
 */
class SettingsDialog : public QDialog
{
    Q_OBJECT
    Q_PROPERTY(QWidget* currentPage READ currentPage NOTIFY currentPageChanged)

public:
    explicit SettingsDialog(ownCloudGui *gui, QWidget *parent = nullptr);
    ~SettingsDialog() override;

    QWidget* currentPage();

public Q_SLOTS:
    void showFirstPage();
    void showAccount(OCC::AccountState *account);
    void setInitialAccount(OCC::AccountState *account);
    void showIssuesList(OCC::AccountState *account);
    /** @brief Requests the Online status window for the user associated with @p account. */
    void showUserStatus(OCC::AccountState *account);
    /** @brief Requests the Assistant window for the user associated with @p account. */
    void showAssistant(OCC::AccountState *account);
    /** @brief Requests the Search window for the user associated with @p account. */
    void showSearch(OCC::AccountState *account);
    void slotSwitchPage(QAction *action);
    void slotAccountAvatarChanged();
    void slotAccountDisplayNameChanged();

Q_SIGNALS:
    void styleChanged();
    void onActivate();
    void currentPageChanged();

protected:
    /** @brief Refreshes styled surfaces after application palette changes. */
    bool event(QEvent *event) override;
    void reject() override;
    void accept() override;
    void changeEvent(QEvent *) override;
    void showEvent(QShowEvent *event) override;

private Q_SLOTS:
    void accountAdded(OCC::AccountState *);
    void accountRemoved(OCC::AccountState *);

private:
    void customizeStyle();
    void requestStyleUpdate();
    /** @brief Shows the Add account action only when an account may be configured. */
    void updateAddAccountActionVisibility();
    /** @brief Returns the current user-model index for @p account, or -1 if it is not found. */
    [[nodiscard]] int userIndexForAccount(OCC::AccountState *account) const;
    void updateAccountAvatar(const Account *account);
    void addSettingsPage(const QString &iconPath, const QString &title, QWidget *settingsPage, bool updateChannelAware = false);

#ifdef Q_OS_MACOS
    /** @brief Resizes the window to the height of the current page, as macOS Settings windows do. */
    void fitHeightToCurrentPage(bool animated);
#endif

    QAction *createColorAwareAction(const QString &iconName, const QString &fileName);
    QAction *createActionWithIcon(const QIcon &icon, const QString &text, const QString &iconPath = QString());

    QActionGroup *_actionGroup;
    // Maps the actions from the action group to the corresponding widgets
    QHash<QAction *, QWidget *> _actionGroupWidgets;

    // Maps the action in the dialog to their according account. Needed in
    // case the account avatar changes
    QHash<const Account *, QAction *> _actionForAccount;

    QToolBar *_toolBar;
    QStackedWidget *_stack = nullptr;
    QAction *_addAccountAction = nullptr;
    QAction *_firstNonAccountAction = nullptr;
#ifdef Q_OS_MACOS
    Mac::SettingsToolbar *_macToolbar = nullptr;
#endif

    ownCloudGui *_gui;
    bool _styleUpdatePending = false;
    bool _updatingStyle = false;
    OCC::AccountState *_initialAccount = nullptr;

    void setupUi();
};
}

#endif // SETTINGSDIALOG_H
