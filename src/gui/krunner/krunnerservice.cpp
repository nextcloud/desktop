/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "krunnerservice.h"

#include "account.h"
#include "config.h"
#include "folderman.h"
#include "guiutility.h"
#include "krunnerfilematcher.h"
#include "krunnerfilesearchjob.h"

#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDesktopServices>
#include <QLoggingCategory>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace
{
constexpr auto activationTokenVariable = "XDG_ACTIVATION_TOKEN";
}

namespace OCC
{

Q_LOGGING_CATEGORY(lcKRunnerService, "nextcloud.gui.krunner.service", QtInfoMsg)

QDBusArgument &operator<<(QDBusArgument &argument, const KRunnerMatch &match)
{
    argument.beginStructure();
    argument << match.id << match.text << match.iconName << match.categoryRelevance << match.relevance << match.properties;
    argument.endStructure();
    return argument;
}

const QDBusArgument &operator>>(const QDBusArgument &argument, KRunnerMatch &match)
{
    argument.beginStructure();
    argument >> match.id >> match.text >> match.iconName >> match.categoryRelevance >> match.relevance >> match.properties;
    argument.endStructure();
    return argument;
}

QDBusArgument &operator<<(QDBusArgument &argument, const KRunnerAction &action)
{
    argument.beginStructure();
    argument << action.id << action.text << action.iconName;
    argument.endStructure();
    return argument;
}

const QDBusArgument &operator>>(const QDBusArgument &argument, KRunnerAction &action)
{
    argument.beginStructure();
    argument >> action.id >> action.text >> action.iconName;
    argument.endStructure();
    return argument;
}

KRunnerService::KRunnerService(AccountsProvider accountsProvider, std::chrono::milliseconds debounceInterval, QObject *parent)
    : QObject(parent)
    , _accountsProvider(std::move(accountsProvider))
{
    qDBusRegisterMetaType<KRunnerMatch>();
    qDBusRegisterMetaType<QList<KRunnerMatch>>();
    qDBusRegisterMetaType<KRunnerAction>();
    qDBusRegisterMetaType<QList<KRunnerAction>>();

    _debounceTimer.setSingleShot(true);
    _debounceTimer.setInterval(debounceInterval);
    connect(&_debounceTimer, &QTimer::timeout, this, &KRunnerService::startSearch);
}

KRunnerService::~KRunnerService()
{
    cancelRequest();
}

QString KRunnerService::serviceName()
{
    return QStringLiteral(APPLICATION_REV_DOMAIN ".KRunner");
}

QString KRunnerService::objectPath()
{
    return u"/runner"_s;
}

bool KRunnerService::registerObject(QDBusConnection connection)
{
    return connection.registerObject(objectPath(), this, QDBusConnection::ExportScriptableSlots);
}

bool KRunnerService::registerOnSessionBus()
{
    auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        qCInfo(lcKRunnerService) << "No session bus, KRunner search is not available";
        return false;
    }
    if (!registerObject(bus) || !bus.registerService(serviceName())) {
        qCWarning(lcKRunnerService) << "Could not register" << serviceName() << "on the session bus:" << bus.lastError().message();
        return false;
    }
    return true;
}

QList<KRunnerAction> KRunnerService::Actions()
{
    return {
        {.id = KRunnerFileMatcher::openContainingFolderActionId, .text = tr("Open containing folder"), .iconName = u"document-open-folder"_s},
        {.id = KRunnerFileMatcher::openInBrowserActionId, .text = tr("Open in browser"), .iconName = u"internet-web-browser"_s},
    };
}

QList<KRunnerMatch> KRunnerService::Match(const QString &query)
{
    if (!calledFromDBus()) {
        return {};
    }
    cancelRequest();
    if (!KRunnerFileMatcher::isSearchableQuery(query)) {
        return {};
    }

    setDelayedReply(true);
    _request = message();
    _requestConnection = connection();
    _query = query;
    _debounceTimer.start();
    return {};
}

void KRunnerService::startSearch()
{
    const auto job = new KRunnerFileSearchJob(_accountsProvider(), _query, KRunnerFileSearchJob::defaultTimeout, this);
    _searchJob = job;
    connect(job, &KRunnerFileSearchJob::finished, this, [this, job](const QList<KRunnerMatch> &matches) {
        if (job == _searchJob) {
            replyToRequest(matches);
        }
    });
    job->start();
}

void KRunnerService::replyToRequest(const QList<KRunnerMatch> &matches)
{
    if (_request.type() != QDBusMessage::MethodCallMessage) {
        return;
    }
    _requestConnection.send(_request.createReply(QVariant::fromValue(matches)));
    _request = QDBusMessage();
}

void KRunnerService::cancelRequest()
{
    _debounceTimer.stop();
    if (_searchJob) {
        _searchJob->abort();
        _searchJob.clear();
    }
    replyToRequest({});
}

void KRunnerService::Run(const QString &matchId, const QString &actionId)
{
    const auto target = KRunnerFileMatcher::targetFromMatchId(matchId);
    if (!target) {
        qCWarning(lcKRunnerService) << "Ignoring unknown match id" << matchId;
        return;
    }

    const auto localFiles = localFilesFor(accountForId(target->accountId), target->serverPath);
    const auto url = KRunnerFileMatcher::urlToOpen(actionId, localFiles, target->webUrl);
    if (!url.isValid()) {
        qCWarning(lcKRunnerService) << "Ignoring unknown action" << actionId;
        return;
    }
    openUrl(url);
}

void KRunnerService::SetActivationToken(const QString &token)
{
    _activationToken = token;
}

AccountStatePtr KRunnerService::accountForId(const QString &accountId) const
{
    const auto accounts = _accountsProvider();
    const auto it = std::find_if(accounts.cbegin(), accounts.cend(), [&accountId](const AccountStatePtr &accountState) {
        return accountState && accountState->account() && accountState->account()->id() == accountId;
    });
    return it != accounts.cend() ? *it : AccountStatePtr();
}

QStringList KRunnerService::localFilesFor(const AccountStatePtr &accountState, const QString &serverPath) const
{
    const auto folderMan = FolderMan::instance();
    if (!accountState || serverPath.isEmpty() || !folderMan) {
        return {};
    }
    const auto localFiles = folderMan->findFileInLocalFolders(serverPath, accountState->account());
    if (!localFiles.isEmpty()) {
        return localFiles;
    }
    return folderMan->findFileInLocalFolders(serverPath + QStringLiteral(APPLICATION_DOTVIRTUALFILE_SUFFIX), accountState->account());
}

void KRunnerService::openUrl(const QUrl &url)
{
    // Lets the opened application take focus on Wayland.
    const auto hasActivationToken = !_activationToken.isEmpty();
    if (hasActivationToken) {
        qputenv(activationTokenVariable, _activationToken.toUtf8());
        _activationToken.clear();
    }

    if (!url.isLocalFile()) {
        Utility::openBrowser(url);
    } else if (url.toLocalFile().endsWith(QStringLiteral(APPLICATION_DOTVIRTUALFILE_SUFFIX))) {
        Q_EMIT openVirtualFileRequested(url.toLocalFile());
    } else {
        QDesktopServices::openUrl(url);
    }

    if (hasActivationToken) {
        qunsetenv(activationTokenVariable);
    }
}

}
