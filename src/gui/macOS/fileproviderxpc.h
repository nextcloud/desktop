/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QDateTime>
#include <QHash>
#include <QObject>
#include <QSet>
#include <QStringList>
#include <QTimer>

#include <functional>
#include <optional>

#include "accountstate.h"
#include "fileproviderxpcconnection.h"

namespace OCC::Mac {

class FileProvider;

/*
 * Establishes communication between the app and the file provider extension processes.
 * This is done via services exposed by the file provider extension through XPC.
 * Note that this is for desktop client app to file provider extension communication only, not the other way around.
 * This is because the extension does not have a way to communicate with the client through XPC.
 */
class FileProviderXPC : public QObject
{
    Q_OBJECT

public:
    explicit FileProviderXPC(QObject *parent = nullptr);
    ~FileProviderXPC() override;

    [[nodiscard]] bool fileProviderDomainReachable(const QString &fileProviderDomainIdentifier);
    [[nodiscard]] bool processFileIdsChanged(const QString &fileProviderDomainIdentifier, const QList<qint64> &fileIds) const;

public Q_SLOTS:
    void connectToFileProviderDomains();
    void authenticateFileProviderDomains();
    void authenticateFileProviderDomain(QString fileProviderDomainIdentifier);
    void unauthenticateFileProviderDomain(QString fileProviderDomainIdentifier, bool forgetPassword, std::function<void()> onOffline = {});

    void setIgnoreList() const;

private Q_SLOTS:
    //! Reconnect and authenticate every domain whose extension stopped answering, as after a restart of fileproviderd.
    void checkFileProviderDomains();

private:
    friend class FileProvider;

    [[nodiscard]] std::optional<bool> fileProviderDomainHasDirtyUserData(const QString &fileProviderDomainIdentifier) const;

    void disconnectFromFileProviderDomains();
    void disconnectFromFileProviderDomain(const QString &fileProviderDomainIdentifier);
    //! Replace the connection to a domain's extension and send it the account and the ignore list again.
    //! Returns whether the extension answered on the new connection.
    bool reconnectFileProviderDomain(const QString &fileProviderDomainIdentifier);
    quint64 beginAccountSessionRequest(const QString &domainIdentifier);
    void restoreAccountSession(const QString &domainIdentifier);
    void sendAccountWithdrawal(QString domainIdentifier);
    void stopBeforeConfiguring(QString domainIdentifier);
    void configureAccountSession(QString domainIdentifier, QString stopIdentifier = {});

    struct AccountRestart {
        QString stopIdentifier;
        QStringList binding;
    };

    struct AccountWithdrawal {
        bool forgetPassword = false;
        std::function<void()> onOffline;
    };

    QHash<QString, quint64> _accountSessionRequests;
    QHash<QString, QStringList> _activeAccountBindings;
    QHash<QString, AccountRestart> _accountRestarts;
    QHash<QString, AccountWithdrawal> _accountWithdrawals;
    QSet<QString> _accountSetupRetries;
    quint64 _nextAccountSessionRequest = 0;

    //! keys are File Provider domain identifiers
    FileProviderXPCUtils::ClientCommunicationConnections _clientCommConnections;
    //! keys are File Provider domain identifiers
    QHash<QString, QDateTime> _unreachableFileProviderDomains;

    //! XPC does not tell the app when fileproviderd replaces the extension process, so the app asks.
    QTimer _reachabilityTimer;
};

} // namespace OCC::Mac
