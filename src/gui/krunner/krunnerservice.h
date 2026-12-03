/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountstate.h"
#include "krunneraction.h"
#include "krunnermatch.h"

#include <QDBusArgument>
#include <QDBusConnection>
#include <QDBusContext>
#include <QDBusMessage>
#include <QList>
#include <QObject>
#include <QPointer>
#include <QTimer>

#include <chrono>
#include <functional>

namespace OCC
{

class KRunnerFileSearchJob;

QDBusArgument &operator<<(QDBusArgument &argument, const KRunnerMatch &match);
const QDBusArgument &operator>>(const QDBusArgument &argument, KRunnerMatch &match);
QDBusArgument &operator<<(QDBusArgument &argument, const KRunnerAction &action);
const QDBusArgument &operator>>(const QDBusArgument &argument, KRunnerAction &action);

/**
 * @brief Serves the org.kde.krunner1 D-Bus interface so that KDE Plasma's search (KRunner)
 * finds files on the user's Nextcloud accounts, including files that are not synced locally.
 *
 * Match searches file names on the server once the query has not changed for the debounce
 * interval. KRunner calls Match on every keystroke, so a new query answers the previous
 * outstanding request with no matches and cancels its search.
 *
 * Run opens the local copy if the file is in a
 * sync folder, lets the client download and open it if it is a virtual file placeholder,
 * and opens it in the web interface otherwise.
 */
class KRunnerService : public QObject, protected QDBusContext
{
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.kde.krunner1")

public:
    using AccountsProvider = std::function<QList<AccountStatePtr>()>;

    /** @brief Same delay as the tray's unified search before a query is sent to the server. */
    static constexpr auto defaultDebounceInterval = std::chrono::milliseconds(300);

    explicit KRunnerService(AccountsProvider accountsProvider, std::chrono::milliseconds debounceInterval = defaultDebounceInterval, QObject *parent = nullptr);
    ~KRunnerService() override;

    /** @brief Well-known session bus name, as referenced by the installed KRunner plugin file. */
    [[nodiscard]] static QString serviceName();
    [[nodiscard]] static QString objectPath();

    /** @brief Exports the runner on @p connection at objectPath(). */
    bool registerObject(QDBusConnection connection);

    /** @brief Exports the runner on the session bus and claims serviceName(). */
    bool registerOnSessionBus();

public Q_SLOTS:
    Q_SCRIPTABLE QList<OCC::KRunnerAction> Actions();
    Q_SCRIPTABLE QList<OCC::KRunnerMatch> Match(const QString &query);
    Q_SCRIPTABLE void Run(const QString &matchId, const QString &actionId);
    Q_SCRIPTABLE void SetActivationToken(const QString &token);

Q_SIGNALS:
    /** @brief Requests download and opening of a virtual file placeholder. */
    void openVirtualFileRequested(const QString &placeholderPath);

private:
    void startSearch();
    /** @brief Answers the outstanding Match request, if any, with @p matches. */
    void replyToRequest(const QList<KRunnerMatch> &matches);
    /** @brief Answers the outstanding Match request with no matches and cancels its search. */
    void cancelRequest();
    [[nodiscard]] AccountStatePtr accountForId(const QString &accountId) const;
    [[nodiscard]] QStringList localFilesFor(const AccountStatePtr &accountState, const QString &serverPath) const;
    void openUrl(const QUrl &url);

    AccountsProvider _accountsProvider;
    QString _activationToken;

    QTimer _debounceTimer;
    QString _query;
    QDBusMessage _request;
    QDBusConnection _requestConnection{QString()};
    QPointer<KRunnerFileSearchJob> _searchJob;
};

}
