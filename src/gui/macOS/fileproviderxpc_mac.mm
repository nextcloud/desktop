/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "common/utility.h"
#include "fileproviderxpc.h"

#include <QCoreApplication>
#include <QLoggingCategory>
#include <QPointer>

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
        return state == OCC::AccountState::SignedOut || state == OCC::AccountState::AskingCredentials || state == OCC::AccountState::RedirectDetected
            || state == OCC::AccountState::NeedToSignTermsOfService;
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
    _accountSetupRetries.remove(fileProviderDomainIdentifier);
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
    _activeAccountBindings.removeIf(domainWasRemoved);
    _accountRestarts.removeIf(domainWasRemoved);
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
        } else if (!accountWithdrawnFromExtension(accountState->state())) {
            const auto binding = _activeAccountBindings.value(fileProviderDomainIdentifier);
            if (_accountSetupRetries.contains(fileProviderDomainIdentifier) || (!binding.isEmpty() && binding != accountBinding(*accountState->account()))) {
                authenticateFileProviderDomain(fileProviderDomainIdentifier);
            }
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
        }
    });
    return request;
}

void FileProviderXPC::authenticateFileProviderDomain(const QString fileProviderDomainIdentifier)
{
    const auto accountState = AccountManager::instance()->accountFromFileProviderDomainIdentifier(fileProviderDomainIdentifier);

    if (!accountState) {
        qCWarning(lcFileProviderXPC) << "Account state is null for file provider domain to authenticate" << fileProviderDomainIdentifier;
        return;
    }

    if (accountWithdrawnFromExtension(accountState->state())) {
        unauthenticateFileProviderDomain(fileProviderDomainIdentifier, accountState->state() == AccountState::SignedOut);
        return;
    }

    if (_accountWithdrawals.remove(fileProviderDomainIdentifier)) {
        _accountSessionRequests.remove(fileProviderDomainIdentifier);
    }

    if (!_clientCommConnections.contains(fileProviderDomainIdentifier)) {
        reconnectFileProviderDomain(fileProviderDomainIdentifier);
        return;
    }

    // A pending stop reads the latest account before starting. A pending configure checks for updates on reply.
    if (_accountSessionRequests.contains(fileProviderDomainIdentifier) && _accountSetupRetries.contains(fileProviderDomainIdentifier)) {
        return;
    }

    _accountSetupRetries.insert(fileProviderDomainIdentifier);
    const auto binding = accountBinding(*accountState->account());
    const auto restart = _accountRestarts.constFind(fileProviderDomainIdentifier);
    const auto active = _activeAccountBindings.constFind(fileProviderDomainIdentifier);
    if (restart != _accountRestarts.cend() && restart->binding == binding) {
        configureAccountSession(fileProviderDomainIdentifier, restart->stopIdentifier);
    } else if (restart == _accountRestarts.cend() && (active == _activeAccountBindings.cend() || *active == binding)) {
        configureAccountSession(fileProviderDomainIdentifier);
    } else {
        stopBeforeConfiguring(fileProviderDomainIdentifier);
    }
}

void FileProviderXPC::stopBeforeConfiguring(const QString fileProviderDomainIdentifier)
{
    _accountRestarts.remove(fileProviderDomainIdentifier);
    const auto clientCommConnection = _clientCommConnections.value(fileProviderDomainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;
    const auto owner = QPointer(this);
    const auto request = beginAccountSessionRequest(fileProviderDomainIdentifier);
    [service stopAccountSessionForgettingPassword:NO
                                completionHandler:^(NSString *stopIdentifier) {
                                    QMetaObject::invokeMethod(
                                        QCoreApplication::instance(),
                                        [owner, fileProviderDomainIdentifier, request, stopIdentifier] {
                                            if (!owner || owner->_accountSessionRequests.value(fileProviderDomainIdentifier) != request) {
                                                return;
                                            }

                                            if (stopIdentifier == nil) {
                                                owner->_accountSessionRequests.remove(fileProviderDomainIdentifier);
                                                return;
                                            }

                                            owner->configureAccountSession(fileProviderDomainIdentifier, QString::fromNSString(stopIdentifier));
                                        },
                                        Qt::QueuedConnection);
                                }];
}

void FileProviderXPC::configureAccountSession(const QString domainIdentifier, const QString stopIdentifier)
{
    const auto accountState = AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdentifier);
    if (!accountState || accountWithdrawnFromExtension(accountState->state())) {
        _accountSessionRequests.remove(domainIdentifier);
        _accountSetupRetries.remove(domainIdentifier);
        return;
    }

    const auto account = accountState->account();
    const auto binding = accountBinding(*account);
    const auto resumeStoppedSession = !stopIdentifier.isNull();
    if (resumeStoppedSession) {
        _accountRestarts.insert(domainIdentifier, {stopIdentifier, binding});
    }
    const auto credentials = account->credentials();
    NSString *const user = binding.at(0).toNSString();
    NSString *const userId = binding.at(1).toNSString();
    NSString *const serverUrl = binding.at(2).toNSString();
    NSString *const password = credentials->password().toNSString();
    NSString *const userAgent = QString::fromUtf8(Utility::userAgentString()).toNSString();

    const auto clientCommConnection = _clientCommConnections.value(domainIdentifier);
    const auto service = (__bridge NSObject<ClientCommunicationProtocol> *)clientCommConnection.clientCommunicationService;
    const auto owner = QPointer(this);
    const auto request = beginAccountSessionRequest(domainIdentifier);
    [service configureAccountWithUser:user
                               userId:userId
                            serverUrl:serverUrl
                             password:password
                            userAgent:userAgent
                            afterStop:resumeStoppedSession ? stopIdentifier.toNSString() : nil
                    completionHandler:^(NSError *error) {
                        QMetaObject::invokeMethod(
                            QCoreApplication::instance(),
                            [owner, domainIdentifier, request, binding, password, resumeStoppedSession, error] {
                                if (!owner || owner->_accountSessionRequests.value(domainIdentifier) != request) {
                                    return;
                                }

                                owner->_accountSessionRequests.remove(domainIdentifier);
                                const auto current = AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdentifier);
                                if (!current || accountWithdrawnFromExtension(current->state())) {
                                    owner->_accountSetupRetries.remove(domainIdentifier);
                                    owner->_accountRestarts.remove(domainIdentifier);
                                    return;
                                }

                                const auto isSetupError = [error](FileProviderAccountSetupErrorCode code) {
                                    return [error.domain isEqualToString:FileProviderAccountSetupErrorDomain] && error.code == code;
                                };
                                const auto invalidStopIdentifier = resumeStoppedSession && isSetupError(FileProviderAccountSetupErrorInvalidStopIdentifier);
                                if (!error || invalidStopIdentifier) {
                                    owner->_accountRestarts.remove(domainIdentifier);
                                }

                                if (error) {
                                    qCWarning(lcFileProviderXPC) << "File provider did not accept account configuration for" << domainIdentifier << error;
                                } else {
                                    owner->_activeAccountBindings.insert(domainIdentifier, binding);
                                    owner->_accountSetupRetries.remove(domainIdentifier);
                                }

                                if (invalidStopIdentifier) {
                                    owner->configureAccountSession(domainIdentifier);
                                } else if (accountBinding(*current->account()) != binding
                                           || current->account()->credentials()->password() != QString::fromNSString(password)) {
                                    owner->authenticateFileProviderDomain(domainIdentifier);
                                } else if (!error) {
                                    FileProvider::instance()->domainManager()->signalEnumeratorChanged(current->account().data());
                                } else if (!resumeStoppedSession && isSetupError(FileProviderAccountSetupErrorStopRequired)) {
                                    owner->stopBeforeConfiguring(domainIdentifier);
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

    _accountSetupRetries.remove(fileProviderDomainIdentifier);
    _activeAccountBindings.remove(fileProviderDomainIdentifier);
    _accountRestarts.remove(fileProviderDomainIdentifier);
    const auto wasPending = _accountWithdrawals.contains(fileProviderDomainIdentifier);
    auto &withdrawal = _accountWithdrawals[fileProviderDomainIdentifier];
    if (!wasPending || (forgetPassword && !withdrawal.forgetPassword)) {
        _accountSessionRequests.remove(fileProviderDomainIdentifier);
    }
    withdrawal.forgetPassword = withdrawal.forgetPassword || forgetPassword;
    if (onOffline) {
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
        return;
    }

    const auto request = beginAccountSessionRequest(domainIdentifier);
    const auto owner = QPointer(this);
    [service stopAccountSessionForgettingPassword:withdrawal->forgetPassword
                                completionHandler:^(NSString *stopIdentifier) {
                                    QMetaObject::invokeMethod(
                                        QCoreApplication::instance(),
                                        [owner, domainIdentifier, request, stopIdentifier] {
                                            if (!owner || owner->_accountSessionRequests.value(domainIdentifier) != request) {
                                                return;
                                            }

                                            owner->_accountSessionRequests.remove(domainIdentifier);
                                            if (stopIdentifier == nil) {
                                                return;
                                            }

                                            // Disconnection can prevent the app from reaching the extension to retry.
                                            const auto completed = owner->_accountWithdrawals.take(domainIdentifier);
                                            if (completed.onOffline) {
                                                completed.onOffline();
                                            }
                                        },
                                        Qt::QueuedConnection);
                                }];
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
