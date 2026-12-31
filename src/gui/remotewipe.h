/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef REMOTEWIPE_H
#define REMOTEWIPE_H

#include "accountmanager.h"
#include <QNetworkAccessManager>
#include <QPointer>
#include <QTimer>
#include <functional>

class QJsonDocument;
class TestRemoteWipe;

namespace OCC {

class RemoteWipe : public QObject
{
    Q_OBJECT
public:
    explicit RemoteWipe(AccountPtr account, QObject *parent = nullptr);
    void retrieveAppPassword();

Q_SIGNALS:
    /**
     * Notify if wipe was requested
     */
    void authorized(OCC::AccountState*);

    /**
     * Notify if user only needs to login again
     */
    void askUserCredentials();

    void acknowledgementFinished(bool accepted);

public Q_SLOTS:
    /**
     * Once receives a 401 or 403 status response it will do a fetch to
     * <server>/index.php/core/wipe/check
     */
    void startCheckJobWithAppPassword(QString);

private Q_SLOTS:
    /**
     * If wipe is requested, delete account and data, if not continue by asking
     * the user to login again
     */
    void slotCheckJob();

    /**
     * Local sync folders were wiped, this will now remove the account.
     */
    void slotWipeDone(OCC::AccountState *accountState, bool);

    /**
     * Once the client has wiped all the required data a POST to
     * <server>/index.php/core/wipe/success
     */
    void notifyServerSuccess();
    void slotNotifyServerSuccessFinished();


private:
    QNetworkReply *postToken(const QString &path);
    void finishCleanup(bool credentialsRemoved);
    void cleanupFailed();
    static bool awaitingAuthentication(const AccountState *state);
    static bool wipeFileProvider(AccountState *state);
    std::function<bool(AccountState *)> _wipeFileProvider = wipeFileProvider;
    QPointer<QTimer> _passwordLookup;
    QTimer _cleanupTimer;
    QTimer _retryTimer;
    quint64 _generation = 0;
    int _attempt = 0;
    bool _wiping = false;
    AccountPtr _account;
    QString _appPassword;
    bool _canWipeLocalFiles = false;
    QNetworkAccessManager *_networkManager = nullptr;
    QNetworkReply *_networkReplyCheck = nullptr;
    QNetworkReply *_networkReplySuccess = nullptr;

    friend class ::TestRemoteWipe;
};
}
#endif // REMOTEWIPE_H
