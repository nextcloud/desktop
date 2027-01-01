/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2013 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef SOCKETAPI_H
#define SOCKETAPI_H

#include "accountfwd.h"
#include "common/syncfilestatus.h"
#include "common/syncjournalfilerecord.h"
#include "syncfileitem.h"

#include "config.h"

#include <QLocalServer>

#include <QUrl>
class QLocalSocket;
class QFileInfo;

namespace OCC
{
class SyncFileStatus;
class Folder;
class SocketListener;
class DirectEditor;
class SocketApiJob;
class SocketApiJobV2;

namespace Mac
{
class FinderSyncService;
}

Q_DECLARE_LOGGING_CATEGORY(lcSocketApi)

#ifdef Q_OS_MACOS
QUrl socketApiSocketUrl();
#endif

/**
 * @brief The SocketApi class
 * @ingroup gui
 */
class SocketApi : public QObject
{
    Q_OBJECT

    Q_PROPERTY(QString socketPath READ socketPath NOTIFY socketPathChanged FINAL)

    enum SharingContextItemEncryptedFlag {
        EncryptedItem,
        NotEncryptedItem,
    };

    enum SharingContextItemRootEncryptedFolderFlag {
        RootEncryptedFolder,
        NonRootEncryptedFolder,
    };

    // Allow FinderSyncService to access FileData for XPC communication
    friend class Mac::FinderSyncService;

public:
    /** @brief Separates the paths in the argument of commands that accept several files. */
    static constexpr auto RecordSeparator = QChar{u'\x1e'};

    explicit SocketApi(QObject *parent = nullptr);
    ~SocketApi() override;

    [[nodiscard]] QString socketPath() const;

    /**
     * @brief Runs a command that a file manager or openVFS sent, whatever transport it used.
     *
     * Some commands finish later. They keep @p listener until they have sent their reply.
     */
    void dispatchCommand(const QByteArray &command, const QString &rawArgument, const QSharedPointer<SocketListener> &listener);

    /** @brief Also sends all broadcast messages to a listener without a socket. There can only be one. */
    void addListener(const QSharedPointer<SocketListener> &listener);

    /** @brief Returns the local paths of all folders that can currently sync, without a trailing slash. */
    [[nodiscard]] static QStringList syncedFolderPaths();

    /** @brief Returns the translated and branded strings by name, or only the string called @p name. */
    [[nodiscard]] QMap<QString, QString> strings(const QString &name = {});

    /**
     * @brief Returns the context menu entries for the selected @p files.
     *
     * Each entry has a "command", "flags" and a "text". An entry with the flag "d" is disabled.
     */
    [[nodiscard]] QList<QMap<QString, QString>> menuItems(const QStringList &files);

public Q_SLOTS:
    void slotUpdateFolderView(OCC::Folder *f);
    void slotUnregisterPath(const QString &alias);
    void slotRegisterPath(const QString &alias);
    void broadcastStatusPushMessage(const QString &systemPath, OCC::SyncFileStatus fileStatus);

Q_SIGNALS:
    void shareCommandReceived(const QString &localPath, const QString &fileId);
    void fileActivityCommandReceived(const QString &localPath);
    void fileActionsCommandReceived(const QString &localPath);
    void governanceLabelsCommandReceived(OCC::AccountPtr account, const QString &filePath, const QString &fileId);
    void resolveConflictCommandReceived(const QString &conflictedPath, const QString &basePath, const QString &baseName, const QString &folderAlias);
    void moveItemCommandReceived(const QString &localPath, const QString &defaultTarget);

    void socketPathChanged();

private Q_SLOTS:
    static void copyUrlToClipboard(const QString &link);
    static void emailPrivateLink(const QString &link);
    static void openPrivateLink(const QString &link);

private:
    // Helper structure for getting information on a file
    // based on its local path - used for nearly all remote
    // actions.
    struct FileData {
        static FileData get(const QString &localFile);
        [[nodiscard]] SyncFileStatus syncFileStatus() const;
        [[nodiscard]] SyncJournalFileRecord journalRecord() const;
        [[nodiscard]] FileData parentFolder() const;

        // Relative path of the file locally, without any vfs suffix
        [[nodiscard]] QString folderRelativePathNoVfsSuffix() const;

        [[nodiscard]] bool isFolderEmpty() const;

        Folder *folder = nullptr;
        // Absolute path of the file locally. (May be a virtual file)
        QString localPath;
        // Relative path of the file locally, as in the DB. (May be a virtual file)
        QString folderRelativePath;
        // Path of the file on the server (In case of virtual file, it points to the actual file)
        QString serverRelativePath;
    };

    void slotNewConnection();
    void slotReadSocket(QIODevice *socket);
#ifdef Q_OS_WIN
    static bool isWindowsPipeClientInCurrentSession(const QLocalSocket &socket);
#endif

    void broadcastMessage(const QString &msg, bool doWait = false);

    // opens share dialog, sends reply
    void processShareRequest(const QString &localFile, SocketListener *listener);
    void processLeaveShareRequest(const QString &localFile, SocketListener *listener);
    void processFileActivityRequest(const QString &localFile);
    void processEncryptRequest(const QString &localFile);
    void processFileActionsRequest(const QString &localFile);

    Q_INVOKABLE void command_RETRIEVE_FOLDER_STATUS(const QString &argument, OCC::SocketListener *listener);
    Q_INVOKABLE void command_RETRIEVE_FILE_STATUS(const QString &argument, OCC::SocketListener *listener);

    Q_INVOKABLE void command_VERSION(const QString &argument, OCC::SocketListener *listener);

    Q_INVOKABLE void command_SHARE_MENU_TITLE(const QString &argument, OCC::SocketListener *listener);

    // The context menu actions
    Q_INVOKABLE void command_ACTIVITY(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_ENCRYPT(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_SHARE(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_LEAVESHARE(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_COPY_PRIVATE_LINK(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_EMAIL_PRIVATE_LINK(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_OPEN_PRIVATE_LINK(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_MAKE_AVAILABLE_LOCALLY(const QString &filesArg, OCC::SocketListener *listener);
    Q_INVOKABLE void command_MAKE_ONLINE_ONLY(const QString &filesArg, OCC::SocketListener *listener);
    Q_INVOKABLE void command_RESOLVE_CONFLICT(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_DELETE_ITEM(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_MOVE_ITEM(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_LOCK_FILE(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_UNLOCK_FILE(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_FILE_ACTIONS(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_FILES_GOVERNANCE_LABELS(const QString &localFile, OCC::SocketListener *listener);
    Q_INVOKABLE void command_V2_HYDRATE_FILE(const QSharedPointer<SocketApiJobV2> &job) const;

    void setFileLock(const QString &localFile, const SyncFileItem::LockStatus lockState) const;

    // Build the internal link and call targetFun.
    void internalLinkUrlHelper(const QString &localFile, const std::function<void(const QString &)> &targetFun);

    /** Sends translated/branded strings that may be useful to the integration */
    Q_INVOKABLE void command_GET_STRINGS(const QString &argument, OCC::SocketListener *listener);

    // Sends the context menu options relating to sharing to listener
    void sendSharingContextMenuOptions(const FileData &fileData,
                                       SocketListener *listener,
                                       SharingContextItemEncryptedFlag itemEncryptionFlag,
                                       SharingContextItemRootEncryptedFolderFlag rootE2eeFolderFlag);
    void sendFileActionsContextMenuOptions(const FileData &fileData, SocketListener *listener);
    void sendEncryptFolderCommandMenuEntries(const QFileInfo &fileInfo,
                                             const FileData &fileData,
                                             const bool isE2eEncryptedPath,
                                             const OCC::SocketListener *const listener) const;

    void
    sendLockFileCommandMenuEntries(const QFileInfo &fileInfo, Folder *const syncFolder, const FileData &fileData, const SocketListener *const listener) const;

    void sendLockFileInfoMenuEntries(const QFileInfo &fileInfo,
                                     Folder *const syncFolder,
                                     const FileData &fileData,
                                     const SocketListener *const listener,
                                     const SyncJournalFileRecord &record) const;

    void sendFilesGovernanceLabelsMenuOptions(const QFileInfo &fileInfo, const FileData &fileData, SocketListener *listener);

    /** Send the list of menu item. (added in version 1.1)
     * argument is a list of files for which the menu should be shown, separated by '\x1e'
     * Reply with  GET_MENU_ITEMS:BEGIN
     * followed by several MENU_ITEM:[Action]:[flag]:[Text]
     * If flag contains 'd', the menu should be disabled
     * and ends with GET_MENU_ITEMS:END
     */
    Q_INVOKABLE void command_GET_MENU_ITEMS(const QString &argument, OCC::SocketListener *listener);

    /// Direct Editing
    Q_INVOKABLE void command_EDIT(const QString &localFile, OCC::SocketListener *listener);
    DirectEditor *getDirectEditorForLocalFile(const QString &localFile);

#if GUI_TESTING
    Q_INVOKABLE void command_ASYNC_ASSERT_ICON_IS_EQUAL(const QSharedPointer<SocketApiJob> &job);
    Q_INVOKABLE void command_ASYNC_LIST_WIDGETS(const QSharedPointer<SocketApiJob> &job);
    Q_INVOKABLE void command_ASYNC_INVOKE_WIDGET_METHOD(const QSharedPointer<SocketApiJob> &job);
    Q_INVOKABLE void command_ASYNC_GET_WIDGET_PROPERTY(const QSharedPointer<SocketApiJob> &job);
    Q_INVOKABLE void command_ASYNC_SET_WIDGET_PROPERTY(const QSharedPointer<SocketApiJob> &job);
    Q_INVOKABLE void command_ASYNC_WAIT_FOR_WIDGET_SIGNAL(const QSharedPointer<SocketApiJob> &job);
    Q_INVOKABLE void command_ASYNC_TRIGGER_MENU_ACTION(const QSharedPointer<SocketApiJob> &job);
#endif

    QString buildRegisterPathMessage(const QString &path);
    void dispatchAsyncCommand(int indexOfMethod, const QByteArray &command, const QString &argument, const QSharedPointer<SocketListener> &listener);
    void dispatchV2Command(int indexOfMethod, const QByteArray &command, const QString &argument, const QSharedPointer<SocketListener> &listener);

    QSet<QString> _registeredAliases;
    QMap<QIODevice *, QSharedPointer<SocketListener>> _listeners;
    QLocalServer _localServer;
    QString m_socketPath;
};
}

#endif // SOCKETAPI_H
