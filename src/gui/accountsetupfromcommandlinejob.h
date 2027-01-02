/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "account.h"
#include "accountfwd.h"

#include <QList>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QUrl>

namespace OCC
{
class AccountState;
class Folder;

class AccountSetupFromCommandLineJob : public QObject
{
    Q_OBJECT

public:
    AccountSetupFromCommandLineJob(QString appPassword,
                                   QString userId,
                                   QUrl serverUrl,
                                   QStringList localDirPaths = {},
                                   bool isVfsEnabled = false,
                                   QStringList remoteDirPaths = {},
                                   QObject *parent = nullptr);

public Q_SLOTS:
    [[nodiscard]] bool handleAccountSetupFromCommandLine();

private Q_SLOTS:
    void checkLastModifiedWithPropfind();

    void accountSetupFromCommandLinePropfindHandleSuccess();

    void accountSetupFromCommandLinePropfindHandleFailure();

    void setupLocalSyncFolders(OCC::AccountState *accountState);

    void printAccountSetupFromCommandLineStatusAndExit(const QString &status, bool isFailure);

    void fetchUserName();

private:
    struct SyncFolder {
        QString localPath;
        QString remotePath;
    };

    /** Pair the local and remote paths in the order they were given.
     *
     * @returns an error message, empty on success.
     */
    [[nodiscard]] QString pairSyncFolders();

    [[nodiscard]] AccountStatePtr findExistingAccount() const;

    /** Whether the account already syncs this local folder with this remote folder. */
    [[nodiscard]] bool isAlreadyConfigured(const SyncFolder &syncFolder) const;

    /** @returns why the local folder cannot be used for a new sync folder, empty if it can. */
    [[nodiscard]] QString localPathError(const QString &localPath) const;

    /** Fill in the default local folder if none was given and check the folders that are not configured yet.
     *
     * @returns an error message, empty on success.
     */
    [[nodiscard]] QString prepareSyncFolders();

    /** Create the local folder if needed and add the sync folder to the account.
     *
     * @returns the new folder, or nullptr with errorMessage set.
     */
    [[nodiscard]] Folder *addSyncFolder(AccountState *accountState, const SyncFolder &syncFolder, QString &errorMessage);

    /** Whether a classic sync folder has to be set up for the new account.
     *
     * With the app-level File Provider mode enabled the account is synced through its
     * File Provider domain and FolderMan refuses to add a classic sync folder.
     */
    [[nodiscard]] bool localSyncFolderRequired() const;

    /** The local folder to use when none was given on the command line.
     *
     * Follows what the account wizard suggests: the configured override, otherwise the
     * theme's default client folder, made unique against the existing sync folders.
     */
    [[nodiscard]] QString defaultLocalDirPath() const;

    QString _appPassword;
    QString _userId;
    QUrl _serverUrl;
    QStringList _localDirPaths;
    bool _isVfsEnabled = true;
    QStringList _remoteDirPaths;
    QList<SyncFolder> _syncFolders;
    bool _accountIsNew = true;

    AccountPtr _account;
};
}
