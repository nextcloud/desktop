/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "krunnerfilesearchjob.h"

#include "account.h"
#include "krunnerfilematcher.h"
#include "networkjobs.h"
#include "theme.h"

#include <QLoggingCategory>
#include <QNetworkReply>
#include <QUrlQuery>

#include <algorithm>
#include <tuple>

using namespace Qt::StringLiterals;

namespace
{
constexpr auto filesSearchPath = "ocs/v2.php/search/providers/files/search"_L1;
constexpr auto ocsSuccessStatusCode = 200;
}

namespace OCC
{

Q_LOGGING_CATEGORY(lcKRunnerFileSearch, "nextcloud.gui.krunner.filesearch", QtInfoMsg)

KRunnerFileSearchJob::KRunnerFileSearchJob(const QList<AccountStatePtr> &accounts, const QString &query, std::chrono::milliseconds timeout, QObject *parent)
    : QObject(parent)
    , _query(query.trimmed())
{
    std::copy_if(accounts.cbegin(), accounts.cend(), std::back_inserter(_accounts), [](const AccountStatePtr &accountState) {
        return accountState && accountState->account() && accountState->isConnected();
    });

    _timeoutTimer.setSingleShot(true);
    _timeoutTimer.setInterval(timeout);
    connect(&_timeoutTimer, &QTimer::timeout, this, [this] {
        qCInfo(lcKRunnerFileSearch) << "File search timed out, reporting partial results";
        finish();
    });
}

void KRunnerFileSearchJob::start()
{
    if (_accounts.isEmpty() || !KRunnerFileMatcher::isSearchableQuery(_query)) {
        QMetaObject::invokeMethod(this, &KRunnerFileSearchJob::finish, Qt::QueuedConnection);
        return;
    }

    QUrlQuery queryParams;
    queryParams.addQueryItem(u"term"_s, _query);
    queryParams.addQueryItem(u"limit"_s, QString::number(resultsPerAccount));

    for (const auto &accountState : std::as_const(_accounts)) {
        const auto job = new JsonApiJob(accountState->account(), filesSearchPath, this);
        job->addQueryParams(queryParams);
        connect(job, &JsonApiJob::jsonReceived, this, [this, accountState, job](const QJsonDocument &reply, int statusCode) {
            accountSearchFinished(accountState, reply, statusCode, job);
        });
        _pendingJobs.append(job);
        job->start();
    }
    _timeoutTimer.start();
}

void KRunnerFileSearchJob::accountSearchFinished(const AccountStatePtr &accountState, const QJsonDocument &reply, int statusCode, JsonApiJob *job)
{
    _pendingJobs.removeAll(job);
    if (_finished) {
        return;
    }

    if (statusCode == ocsSuccessStatusCode) {
        const auto account = accountState->account();
        const auto category = _accounts.size() > 1 ? account->displayName() : Theme::instance()->appNameGUI();
        _matches.append(KRunnerFileMatcher::matchesFromSearchReply(reply, _query, account->id(), account->url(), category));
    } else {
        qCWarning(lcKRunnerFileSearch) << "File search failed for account" << accountState->account()->displayName() << "with status" << statusCode;
    }

    if (_pendingJobs.isEmpty()) {
        finish();
    }
}

void KRunnerFileSearchJob::abort()
{
    if (_finished) {
        return;
    }
    stop();
    deleteLater();
}

void KRunnerFileSearchJob::finish()
{
    if (_finished) {
        return;
    }
    stop();

    std::stable_sort(_matches.begin(), _matches.end(), [](const KRunnerMatch &left, const KRunnerMatch &right) {
        return std::tie(left.categoryRelevance, left.relevance) > std::tie(right.categoryRelevance, right.relevance);
    });
    Q_EMIT finished(_matches);
    deleteLater();
}

void KRunnerFileSearchJob::stop()
{
    _finished = true;
    _timeoutTimer.stop();
    for (const auto &job : std::as_const(_pendingJobs)) {
        if (!job) {
            continue;
        }
        disconnect(job, nullptr, this, nullptr);
        if (job->reply() && job->reply()->isRunning()) {
            job->reply()->abort();
        }
    }
    _pendingJobs.clear();
}
}
