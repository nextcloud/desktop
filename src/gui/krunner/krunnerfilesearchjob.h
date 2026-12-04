/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountstate.h"
#include "krunnermatch.h"

#include <QList>
#include <QObject>
#include <QPointer>
#include <QTimer>

#include <chrono>

namespace OCC
{

class JsonApiJob;

/**
 * @brief Searches file names on every connected account for one KRunner query.
 *
 * Sends one request to the unified search "files" provider
 * (/ocs/v2.php/search/providers/files/search, Nextcloud 20 and later) per account.
 * Accounts whose request fails contribute no matches. After the timeout the job
 * aborts outstanding requests and reports what it has so far.
 *
 * The job emits finished() exactly once and deletes itself afterwards, unless it is aborted.
 */
class KRunnerFileSearchJob : public QObject
{
    Q_OBJECT

public:
    static constexpr auto resultsPerAccount = 10;
    static constexpr auto defaultTimeout = std::chrono::milliseconds(5000);

    KRunnerFileSearchJob(const QList<AccountStatePtr> &accounts,
                         const QString &query,
                         std::chrono::milliseconds timeout = defaultTimeout,
                         QObject *parent = nullptr);

    void start();

    /** @brief Cancels the search without emitting finished() and deletes the job. */
    void abort();

Q_SIGNALS:
    /** @brief Matches of all accounts, highest relevance first. */
    void finished(const QList<OCC::KRunnerMatch> &matches);

private:
    void accountSearchFinished(const AccountStatePtr &accountState, const QJsonDocument &reply, int statusCode, JsonApiJob *job);
    void finish();
    /** @brief Marks the job finished and aborts outstanding requests. */
    void stop();

    QList<AccountStatePtr> _accounts;
    QString _query;
    QList<KRunnerMatch> _matches;
    QList<QPointer<JsonApiJob>> _pendingJobs;
    QTimer _timeoutTimer;
    bool _finished = false;
};

}
