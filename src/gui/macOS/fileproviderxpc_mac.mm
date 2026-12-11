/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "common/utility.h"
#include "fileproviderxpc.h"

#include <QCoreApplication>
#include <QLoggingCategory>
#include <QPointer>
#include <utility>

#include "csync/csync_exclude.h"

#include "libsync/configfile.h"

#include "gui/accountmanager.h"
#include "gui/macOS/fileprovider.h"
#include "gui/macOS/fileproviderdomainmanager.h"
#include "gui/macOS/fileproviderxpc_mac_utils.h"

#import <Foundation/Foundation.h>

static_assert(__has_feature(objc_arc), "File Provider XPC requires ARC.");

namespace {
    constexpr int64_t semaphoreWaitDelta = 1000000000; // 1 seconds
    constexpr auto reachableRetryTimeout = 300; // seconds
    constexpr auto reachabilityCheckInterval = std::chrono::seconds(15);
    constexpr auto accountSessionReplyTimeout = std::chrono::seconds(30);

    //! The states in which the app takes the account back from the extension.
    bool accountWithdrawnFromExtension(const OCC::AccountState::State state)
    {
        return state == OCC::AccountState::SignedOut || state == OCC::AccountState::RedirectDetected || state == OCC::AccountState::NeedToSignTermsOfService;
    }

    bool accountSetupDeferred(const OCC::AccountState::State state)
    {
        return state == OCC::AccountState::AskingCredentials || accountWithdrawnFromExtension(state);
    }

    QStringList accountBinding(const OCC::Account &account)
    {
        return {account.credentials()->user(), account.davUser(), OCC::Mac::FileProviderXPCUtils::urlForFileProviderXPC(account.url())};
    }
}

namespace OCC::Mac {

Q_LOGGING_CATEGORY(lcFileProviderXPC, "nextcloud.gui.macos.fileprovider.xpc", QtInfoMsg)

FileProviderXPC::FileProviderXPC(QObject *parent)
    : QObject{parent}
{
    _reachabilityTimer.setInterval(reachabilityCheckInterval);
    connect(&_reachabilityTimer, &QTimer::timeout, this, &FileProviderXPC::checkFileProviderDomains);
    if (FileProvider::available()) {
        _reachabilityTimer.start();
    }
}

FileProviderXPC::~FileProviderXPC()
{
    disconnectFromFileProviderDomains();
}

void FileProviderXPC::disconnectFromFileProviderDomain(const QString &fileProviderDomainIdentifier)
{
    _accountSessionRequests.remove(fileProviderDomainIdentifier);
    _configuredAccountBindings.remove(fileProviderDomainIdentifier);
    const auto clientCommConnection = _clientCommConnections.take(fileProviderDomainIdentifier);
    [(__bridge_transfer NSXPCConnection *)clientCommConnection.xpcConnection invalidate];
    (void)CFBridgingRelease(clientCommConnection.clientCommunicationService);
}

void FileProviderXPC::disconnectFromFileProviderDomains()
{
    for (const auto &fileProviderDomainIdentifier : _clientCommConnections.keys()) {
        disconnectFromFileProviderDomain(fileProviderDomainIdentifier);
    }
}

void FileProviderXPC::connectToFileProviderDomains()
{
    qCInfo(lcFileProviderXPC) << "Connecting to file provider domains.";

    disconnectFromFileProviderDomains();
    _unreachableFileProviderDomains.clear();
    const auto domainWasRemoved = [](auto it) {
        return !AccountManager::instance()->accountFromFileProviderDomainIdentifier(it.key());
    };
    _accountWithdrawals.removeIf(domainWasRemoved);

    const auto managers = FileProviderXPCUtils::getDomainManagers();
    const auto fpServices = FileProviderXPCUtils::getFileProviderServices(managers);
    const auto connections = FileProviderXPCUtils::connectToFileProviderServices(fpServices);
    
    // Get the FileProviderService singleton from FileProvider
    const auto fileProviderService = FileProvider::instance()->service();
    const auto clientCommConnections = FileProviderXPCUtils::processClientCommunicationConnections(connections, fileProviderService);

    for (const auto &domainIdentifier : clientCommConnections.keys()) {
        const auto clientCommConnection = clientCommConnections.value(domainIdentifier);
        _clientCommConnections.insert(domainIdentifier, clientCommConnection);
    }
    for (const auto &domainIdentifier : _accountWithdrawals.keys()) {
        if (!_clientCommConnections.contains(domainIdentifier)) {
            finishAccountWithdrawal(domainIdentifier, false);
        }
    }
}

void FileProviderXPC::checkFileProviderDomains()
{
    for (const auto &accountState : AccountManager::instance()->accounts()) {
        const auto fileProviderDomainIdentifier = accountState->account()->fileProviderDomainIdentifier();
        if (fileProviderDomainIdentifier.isEmpty()) {
            continue;
        }

        if (!fileProviderDomainReachable(fileProviderDomainIdentifier) || _accountSessionRequests.contains(fileProviderDomainIdentifier)) {
            continue;
        }

        if (_accountWithdrawals.contains(fileProviderDomainIdentifier)) {
            sendAccountWithdrawal(fileProviderDomainIdentifier);
            continue;
        }

        const auto binding = _configuredAccountBindings.constFind(fileProviderDomainIdentifier);
        if (binding == _configuredAccountBindings.cend() || accountSetupDeferred(accountState->state())) {
            continue;
        }
        if (*binding != accountBinding(*accountState->account())) {
            authenticateFileProviderDomain(fileProviderDomainIdentifier);
        }
    }
}

bool FileProviderXPC::reconnectFileProviderDomain(const QString &fileProviderDomainIdentifier)
{
    if (!FileProvider::available()) {
        return false;
    }

    const auto accountState = AccountManager::instance()->accountFromFileProviderDomainIdentifier(fileProviderDomainIdentifier);

    if (!accountState || !accountState->account()) {
        qCWarning(lcFileProviderXPC) << "Could not get account for domain" << fileProviderDomainIdentifier << "during reconnect.";
        return false;
    }

    const auto domain = (NSFileProviderDomain *)(FileProvider::instance()->domainManager()->domainForAccount(accountState->account().data()));

    if (domain == nil) {
        qCWarning(lcFileProviderXPC) << "No file provider domain" << fileProviderDomainIdentifier << "to reconnect.";
        return false;
    }

    const auto manager = [NSFileProviderManager managerForDomain:domain];

    if (manager == nil) {
        qCWarning(lcFileProviderXPC) << "No file provider manager for domain" << fileProviderDomainIdentifier << "during reconnect.";
        return false;
    }

    const auto fpServices = FileProviderXPCUtils::getFileProviderServices(@[ manager ]);
    const auto connections = FileProviderXPCUtils::connectToFileProviderServices(fpServices);
    const auto clientCommConnections = FileProviderXPCUtils::processClientCommunicationConnections(connections, FileProvider::instance()->service());

    for (const auto &domainIdentifier : clientCommConnections.keys()) {
        disconnectFromFileProviderDomain(domainIdentifier);
        _clientCommConnections.insert(domainIdentifier, clientCommConnections.value(domainIdentifier));
    }

    if (!clientCommConnections.isEmpty()) {
        setIgnoreList();
    }
    for (const auto &domainIdentifier : clientCommConnections.keys()) {
        restoreAccountSession(domainIdentifier);
    }

    return clientCommConnections.contains(fileProviderDomainIdentifier);
}

void FileProviderXPC::authenticateFileProviderDomains()
{
    qCInfo(lcFileProviderXPC) << "Authenticating file provider domains...";

    setIgnoreList();
    for (const auto &fileProviderDomainIdentifier : _clientCommConnections.keys()) {
        restoreAccountSession(fileProviderDomainIdentifier);
    }
}

void FileProviderXPC::restoreAccountSession(const QString &domainIdentifier)
{
    if (_accountWithdrawals.contains(domainIdentifier)) {
        sendAccountWithdrawal(domainIdentifier);
    } else {
        authenticateFileProviderDomain(domainIdentifier);
    }
}

quint64 FileProviderXPC::beginAccountSessionRequest(const QString &domainIdentifier)
{
    const auto request = ++_nextAccountSessionRequest;
    _accountSessionRequests.insert(domainIdentifier, request);
    QTimer::singleShot(accountSessionReplyTimeout, this, [this, domainIdentifier, request] {
        if (_accountSessionRequests.value(domainIdentifier) == request) {
            _accountSessionRequests.remove(domainIdentifier);
            qCWarning(lcFileProviderXPC) << "Timed out waiting for account session reply for" << domainIdentifier;
            finishAccountWithdrawal(domainIdentifier, false);
        }
    });
    return request;
}

void FileProviderXPC::authenticateFileProviderDomain(const QString domainIdentifier)
{
    const auto accountState = AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdentifier);

    if (!accountState) {
        qCWarning(lcFileProviderXPC) << "Account state is null for file provider domain to authenticate" << domainIdentifier;
        return;
    }

    if (accountWithdrawnFromExtension(accountState->state()) || (!accountState->isConnected() && accountState->fileProviderPasswordDeletionPending())) {
        unauthenticateFileProviderDomain(domainIdentifier, accountState->shouldForgetCredentials());
        return;
    }
    // A credentials prompt does not end the running File Provider session.
    if (accountState->state() == AccountState::AskingCredentials) {
        return;
    }

    if (_accountWithdrawals.remove(domainIdentifier)) {
        _accountSessionRequests.remove(domainIdentifier);
    }

    if (!_clientCommConnections.contains(domainIdentifier)) {
        reconnectFileProviderDomain(domainIdentifier);
        return;
    }

    // The reply checks for changes made while configuration is in flight.
    if (_accountSessionRequests.contains(domainIdentifier)) {
        return;
    }

    const auto account = accountState->account();
    const auto binding = accountBinding(*account);
    const auto credentials = account->credentials();
    NSString *const user = binding.at(0).toNSString();
    NSString *const userId = binding.at(1).toNSString();
    NSString *const serverUrl = binding.at(2).toNSString();
    NSString *const password = credentials->password().toNSString();
    NSString *const userAgent = QString::fromUtf8(Utility::userAgentString()).toNSString();

    const auto clientCommConnection = _clientCommConnections.value(domainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;
    const auto owner = QPointer(this);
    _configuredAccountBindings.insert(domainIdentifier, {});
    const auto request = beginAccountSessionRequest(domainIdentifier);
    [service configureAccountWithUser:user
                               userId:userId
                            serverUrl:serverUrl
                             password:password
                            userAgent:userAgent
                    completionHandler:^(NSError *error) {
                        QMetaObject::invokeMethod(
                            QCoreApplication::instance(),
                            [owner, domainIdentifier, request, binding, password, error] {
                                if (!owner || owner->_accountSessionRequests.value(domainIdentifier) != request) {
                                    return;
                                }

                                owner->_accountSessionRequests.remove(domainIdentifier);
                                const auto current = AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdentifier);
                                if (!current || accountSetupDeferred(current->state())) {
                                    return;
                                }

                                if (error) {
                                    qCWarning(lcFileProviderXPC) << "File provider did not accept account configuration for" << domainIdentifier << error;
                                }

                                if (accountBinding(*current->account()) != binding
                                    || current->account()->credentials()->password() != QString::fromNSString(password)) {
                                    owner->authenticateFileProviderDomain(domainIdentifier);
                                } else if (!error) {
                                    owner->_configuredAccountBindings.insert(domainIdentifier, binding);
                                    current->clearFileProviderPasswordDeletionPending();
                                    FileProvider::instance()->domainManager()->signalEnumeratorChanged(current->account().data());
                                }
                            },
                            Qt::QueuedConnection);
                    }];
}

void FileProviderXPC::unauthenticateFileProviderDomain(const QString fileProviderDomainIdentifier,
                                                       const bool forgetPassword,
                                                       const std::function<void()> onOffline)
{
    if (fileProviderDomainIdentifier.isEmpty()) {
        return;
    }

    _configuredAccountBindings.remove(fileProviderDomainIdentifier);
    const auto wasPending = _accountWithdrawals.contains(fileProviderDomainIdentifier);
    auto &withdrawal = _accountWithdrawals[fileProviderDomainIdentifier];
    if (!wasPending || (forgetPassword && !withdrawal.forgetPassword)) {
        _accountSessionRequests.remove(fileProviderDomainIdentifier);
    }
    withdrawal.forgetPassword = withdrawal.forgetPassword || forgetPassword;
    if (onOffline && !withdrawal.offlineReported) {
        withdrawal.onOffline = onOffline;
    }
    sendAccountWithdrawal(fileProviderDomainIdentifier);
}

void FileProviderXPC::sendAccountWithdrawal(const QString domainIdentifier)
{
    const auto withdrawal = _accountWithdrawals.constFind(domainIdentifier);
    if (withdrawal == _accountWithdrawals.cend() || _accountSessionRequests.contains(domainIdentifier)) {
        return;
    }

    const auto clientCommConnection = _clientCommConnections.value(domainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;
    if (service == nil) {
        finishAccountWithdrawal(domainIdentifier, false);
        return;
    }

    const auto request = beginAccountSessionRequest(domainIdentifier);
    const auto owner = QPointer(this);
    [service stopAccountSessionForgettingPassword:withdrawal->forgetPassword
                                completionHandler:^(BOOL acknowledged) {
                                    QMetaObject::invokeMethod(
                                        QCoreApplication::instance(),
                                        [owner, domainIdentifier, request, acknowledged] {
                                            if (!owner || owner->_accountSessionRequests.value(domainIdentifier) != request) {
                                                return;
                                            }

                                            owner->_accountSessionRequests.remove(domainIdentifier);
                                            owner->finishAccountWithdrawal(domainIdentifier, acknowledged);
                                        },
                                        Qt::QueuedConnection);
                                }];
}

void FileProviderXPC::finishAccountWithdrawal(const QString &domainIdentifier, bool acknowledged)
{
    const auto withdrawal = _accountWithdrawals.find(domainIdentifier);
    if (withdrawal == _accountWithdrawals.end()) {
        return;
    }

    // Finder goes offline even if the extension cannot confirm that it stopped.
    auto onOffline = std::exchange(withdrawal->onOffline, {});
    if (onOffline) {
        withdrawal->offlineReported = true;
    }
    if (acknowledged) {
        if (withdrawal->forgetPassword) {
            if (const auto account = AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdentifier)) {
                account->clearFileProviderPasswordDeletionPending();
            }
        }
        _accountWithdrawals.erase(withdrawal);
    }
    if (onOffline) {
        onOffline();
    }
}

bool FileProviderXPC::fileProviderDomainReachable(const QString &fileProviderDomainIdentifier)
{
    if (_accountSessionRequests.contains(fileProviderDomainIdentifier)) {
        return true;
    }

    const auto lastUnreachableTime = _unreachableFileProviderDomains.value(fileProviderDomainIdentifier);
    if (lastUnreachableTime.isValid() && lastUnreachableTime.secsTo(QDateTime::currentDateTime()) < ::reachableRetryTimeout) {
        qCDebug(lcFileProviderXPC) << "File provider extension was unreachable less than five minutes ago. Not checking again.";
        return false;
    }

    const auto clientCommConnection = _clientCommConnections.value(fileProviderDomainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;

    // A domain the app never got a connection to counts as unreachable, so it is connected like one which stopped answering.
    __block auto response = false;
    if (service == nil) {
        qCWarning(lcFileProviderXPC) << "Could not get service for file provider domain" << fileProviderDomainIdentifier;
    } else {
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        [service getFileProviderDomainIdentifierWithCompletionHandler:^(NSString *const, NSError *const) {
            response = true;
            dispatch_semaphore_signal(semaphore);
        }];
        dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, semaphoreWaitDelta));
    }

    if (response) {
        _unreachableFileProviderDomains.remove(fileProviderDomainIdentifier);
        return true;
    }

    qCWarning(lcFileProviderXPC) << "Could not reach service of file provider domain" << fileProviderDomainIdentifier
                                 << "going to attempt reconfiguring interface";
    // The extension just answered on the new connection. A ping now would queue behind the account setup sent with it and time out.
    if (reconnectFileProviderDomain(fileProviderDomainIdentifier)) {
        _unreachableFileProviderDomains.remove(fileProviderDomainIdentifier);
        return true;
    }

    // Pinging the old connection again would only wait for the extension which just did not answer.
    _unreachableFileProviderDomains.insert(fileProviderDomainIdentifier, QDateTime::currentDateTime());
    return false;
}

std::optional<bool> FileProviderXPC::fileProviderDomainHasDirtyUserData(const QString &fileProviderDomainIdentifier) const
{
    qCInfo(lcFileProviderXPC) << "Checking for dirty user data in file provider domain" << fileProviderDomainIdentifier;

    const auto clientCommConnection = _clientCommConnections.value(fileProviderDomainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;

    if (service == nil) {
        qCWarning(lcFileProviderXPC) << "Could not get service for file provider domain" << fileProviderDomainIdentifier;
        return std::nullopt;
    }

    __block auto hasDirtyUserData = false;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);

    [service hasDirtyUserDataWithCompletionHandler:^(BOOL dirty) {
        hasDirtyUserData = dirty;
        dispatch_semaphore_signal(semaphore);
    }];

    const auto waitResult = dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, semaphoreWaitDelta));

    if (waitResult != 0) {
        qCWarning(lcFileProviderXPC) << "Timed out while checking for dirty user data in file provider domain" << fileProviderDomainIdentifier;
        return std::nullopt;
    }

    qCInfo(lcFileProviderXPC) << "File provider domain" << fileProviderDomainIdentifier << (hasDirtyUserData ? "has" : "does not have") << "dirty user data";

    return hasDirtyUserData;
}

bool FileProviderXPC::processFileIdsChanged(const QString &fileProviderDomainIdentifier, const QList<qint64> &fileIds) const
{
    const auto clientCommConnection = _clientCommConnections.value(fileProviderDomainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;

    if (service == nil) {
        qCWarning(lcFileProviderXPC) << "Could not get service for file provider domain" << fileProviderDomainIdentifier;
        return false;
    }

    NSMutableArray<NSNumber *> *const nsFileIds = [NSMutableArray arrayWithCapacity:fileIds.size()];

    for (const auto fileId : fileIds) {
        [nsFileIds addObject:@(fileId)];
    }

    __block auto processed = false;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [service processFileIdsChanged:nsFileIds completionHandler:^(BOOL didProcess) {
        processed = didProcess;
        dispatch_semaphore_signal(semaphore);
    }];

    const auto waitResult = dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, semaphoreWaitDelta));

    if (waitResult != 0) {
        qCWarning(lcFileProviderXPC) << "Timed out while forwarding file ID changes to file provider domain"
                                     << fileProviderDomainIdentifier;
        return false;
    }

    return processed;
}

void FileProviderXPC::setIgnoreList() const
{
    ExcludedFiles ignoreList;
    ConfigFile::setupDefaultExcludeFilePaths(ignoreList);
    ignoreList.reloadExcludeFiles();
    const auto qPatterns = ignoreList.activeExcludePatterns();
    qCInfo(lcFileProviderXPC) << "Updating ignore list with" << qPatterns.size() << "patterns";

    const auto mutableNsPatterns = NSMutableArray.array;

    for (const auto &pattern : qPatterns) {
        [mutableNsPatterns addObject:pattern.toNSString()];
    }

    NSArray<NSString *> *const nsPatterns = [mutableNsPatterns copy];

    for (const auto &fileProviderDomainIdentifier : _clientCommConnections.keys()) {
        qCInfo(lcFileProviderXPC) << "Updating ignore list of file provider domain" << fileProviderDomainIdentifier;
        const auto clientCommConnection = _clientCommConnections.value(fileProviderDomainIdentifier);
        const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;
        [service setIgnoreList:nsPatterns];
    }
}

} // namespace OCC::Mac
