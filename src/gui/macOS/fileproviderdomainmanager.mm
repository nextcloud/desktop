/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"

#import <AppKit/AppKit.h>
#import <FileProvider/FileProvider.h>

#include <QDir>
#include <QFileInfo>
#include <QHash>
#include <QLatin1StringView>
#include <QList>
#include <QLoggingCategory>
#include <QUuid>

#include <atomic>
#include <memory>

#include "config.h"
#include "fileprovider.h"
#include "fileproviderdomainmanager.h"
#include "fileprovidersettingscontroller.h"
#include "fileproviderutils.h"
#include "fileproviderutils_mac.h"
#include "fileproviderxpc_mac_utils.h"

#include "gui/accountmanager.h"
#include "libsync/account.h"

static_assert(__has_feature(objc_arc), "fileproviderdomainmanager requires ARC.");

namespace OCC {

Q_LOGGING_CATEGORY(lcMacFileProviderDomainManager, "nextcloud.gui.macfileproviderdomainmanager", QtInfoMsg)

}

namespace OCC {

namespace Mac {

class FileProviderDomainManager::MacImplementation
{
public:
    MacImplementation() = default;
    ~MacImplementation() = default;

    // MARK: - Synchronous NSFileProviderDomainManager Wrappers

    /**
     * @brief Synchronous and logging wrapper for `[NSFileProviderManager addDomain:]`.
     * @return Whether the system confirmed that the domain was added before the wait ended.
     */
    bool addDomain(NSFileProviderDomain *domain)
    {
        qCInfo(lcMacFileProviderDomainManager) << "Adding domain" << domain.identifier;
        return FileProviderUtils::waitForFileProviderRequest("adding domain", ^(FileProviderUtils::RequestReplyHandler reply) {
            [NSFileProviderManager addDomain:domain completionHandler:^(NSError *error) { reply(nil, error); }];
        });
    }

    /**
     * @brief Synchronous and logging wrapper for `[NSFileProviderManager disconnectWithReason:]`.
     */
    static void disconnect(NSFileProviderDomain *domain, const QString &message)
    {
        qCInfo(lcMacFileProviderDomainManager) << "Disconnecting domain" << domain.identifier;
        NSFileProviderManager * const manager = [NSFileProviderManager managerForDomain:domain];
        if (!manager) {
            return;
        }

        NSString *const reason = message.toNSString();
        FileProviderUtils::waitForFileProviderRequest("disconnecting domain", ^(FileProviderUtils::RequestReplyHandler reply) {
            [manager disconnectWithReason:reason
                                  options:NSFileProviderManagerDisconnectionOptionsTemporary
                        completionHandler:^(NSError *error) { reply(nil, error); }];
        });
    }

    /**
     * @brief Synchronous and logging wrapper for `[NSFileProviderManager getDomainsWithCompletionHandler:]`.
     */
    static QList<NSFileProviderDomain *> getDomains(bool *success = nullptr)
    {
        qCInfo(lcMacFileProviderDomainManager) << "Getting all existing domains...";
        const auto domains = FileProviderUtils::fileProviderDomains(success);

        QList<NSFileProviderDomain *> domainsList;
        for (NSFileProviderDomain *const domain in domains) {
            qCInfo(lcMacFileProviderDomainManager) << "Found domain:" << domain.identifier;
            domainsList.append(domain);
        }
        return domainsList;
    }

    /**
     * @brief Get the registered domain with the given identifier.
     * @return The domain, or nil if it is not registered or the domains could not be listed.
     */
    static NSFileProviderDomain *domainWithIdentifier(const QString &identifier)
    {
        for (const auto &domain : getDomains()) {
            if (identifier == QString::fromNSString(domain.identifier)) {
                return domain;
            }
        }

        qCWarning(lcMacFileProviderDomainManager) << "No file provider domain found with identifier" << identifier;
        return nil;
    }

    /**
     * @brief Reconnect a specific file provider domain.
     */
    static bool reconnect(NSFileProviderDomain *domain, bool enumerate = true)
    {
        qCInfo(lcMacFileProviderDomainManager) << "Attempt to reconnect domain" << domain.identifier;
        NSFileProviderManager *const manager = [NSFileProviderManager managerForDomain:domain];
        if (!manager) {
            return false;
        }

        const auto reconnected = FileProviderUtils::waitForFileProviderRequest("reconnecting domain", ^(FileProviderUtils::RequestReplyHandler reply) {
            [manager reconnectWithCompletionHandler:^(NSError *error) { reply(nil, error); }];
        });
        if (reconnected && enumerate) {
            signalEnumerator(domain);
        }
        return reconnected;
    }

    bool deletePassword(NSFileProviderDomain *domain, bool wipe)
    {
        // Sign-out can disconnect the extension before the wipe check finishes.
        if (wipe && domain.disconnected && !reconnect(domain, false)) {
            return false;
        }
        return FileProviderXPCUtils::deletePassword(domain, FileProvider::instance()->service()).value_or(false);
    }

    /**
     * @brief Remove a domain and its local support data after confirmed success.
     * @return The preserved-data path, empty for no data, or nullopt if removal was not confirmed.
     */
    std::optional<QString> removeDomain(NSFileProviderDomain *domain, bool wipe = false, PreservedDataHandler onPreservedData = {})
    {
        qCInfo(lcMacFileProviderDomainManager) << "Removing domain" << domain.identifier;
        const auto passwordDeleted = deletePassword(domain, wipe);
        if (!passwordDeleted) {
            qCWarning(lcMacFileProviderDomainManager) << "Removing domain without confirmed password deletion" << domain.identifier;
        }
        const auto mode = wipe ? NSFileProviderDomainRemovalModeRemoveAll : NSFileProviderDomainRemovalModePreserveDirtyUserData;

        id result = nil;
        const auto removed = FileProviderUtils::waitForFileProviderRequest(
            "removing domain",
            ^(FileProviderUtils::RequestReplyHandler reply) {
                [NSFileProviderManager removeDomain:domain
                                               mode:mode
                                  completionHandler:^(NSURL *dataURL, NSError *error) {
                                      const auto inTime = reply(dataURL, error);
                                      if (!error && dataURL && onPreservedData) {
                                          onPreservedData(QString::fromNSString(dataURL.path));
                                      } else if (!inTime && !error && dataURL) {
                                          qCWarning(lcMacFileProviderDomainManager) << "Late domain removal preserved data at:" << dataURL.path;
                                      }
                                  }];
            },
            &result);
        if (!removed) {
            if (wipe) {
                disconnect(domain, FileProviderDomainManager::tr("Remote wipe pending"));
            }
            return std::nullopt;
        }

        NSURL *const preservedDataURL = result;
        if (preservedDataURL) {
            qCInfo(lcMacFileProviderDomainManager) << "Domain removed with preserved data at:" << preservedDataURL.path;
        }
        const auto cleaned = removeFileProviderDomainData(domain.identifier);
        if (wipe && (preservedDataURL || !passwordDeleted)) {
            return std::nullopt;
        }
        if (wipe && !cleaned) {
            qCWarning(lcMacFileProviderDomainManager) << "File Provider support data cleanup failed" << domain.identifier;
            return std::nullopt;
        }
        qCInfo(lcMacFileProviderDomainManager) << "Removed domain" << domain.identifier;
        return QString::fromNSString(preservedDataURL.path);
    }

    static void signalEnumerator(NSFileProviderDomain *domain)
    {
        qCInfo(lcMacFileProviderDomainManager) << "Signaling enumerator for domain" << domain.identifier;
        NSFileProviderManager * const manager = [NSFileProviderManager managerForDomain:domain];
        if (!manager) {
            return;
        }

        FileProviderUtils::waitForFileProviderRequest("signalling enumerator", ^(FileProviderUtils::RequestReplyHandler reply) {
            [manager signalEnumeratorForContainerItemIdentifier:NSFileProviderWorkingSetContainerItemIdentifier
                                              completionHandler:^(NSError *error) { reply(nil, error); }];
        });
    }

    /**
     * @brief Synchronous wrapper to get the user-visible URL for a domain's root container.
     */
    QString getUserVisibleUrlForDomain(NSFileProviderDomain *domain)
    {
        if (!domain) {
            return {};
        }
        NSFileProviderManager *const manager = [NSFileProviderManager managerForDomain:domain];
        if (!manager) {
            return {};
        }

        const auto url = FileProviderUtils::userVisibleURLForItem(manager, NSFileProviderRootContainerItemIdentifier);
        return QString::fromNSString(url.path);
    }

    // MARK: - Requests Waiting Off the Main Thread

    /**
     * @brief Queue a request for the registered domain with the given identifier.
     *
     * fileproviderd can take seconds to answer, so the request waits for it off the main thread. One serial queue keeps
     * the requests in the order they were queued. Only call this on the main thread.
     *
     * @param identifier Passed by value, because a block keeps only a reference to a reference parameter.
     */
    static void queueRequest(const QString identifier, void (^request)(NSFileProviderDomain *))
    {
        auto cancelled = _queuedRequestsCancelled.value(identifier);
        if (!cancelled) {
            cancelled = std::make_shared<std::atomic_bool>(false);
            _queuedRequestsCancelled.insert(identifier, cancelled);
        }
        dispatch_async(requestQueue(), ^{
            if (*cancelled) {
                return;
            }
            if (const auto domain = domainWithIdentifier(identifier)) {
                request(domain);
            }
        });
    }

    /**
     * @brief Cancel the requests queued for the registered domain with the given identifier, then disconnect it.
     *
     * Queued requests that have not started yet do nothing, and the one in progress finishes first, so the disconnect is
     * the last request the domain receives. Only call this on the main thread, which waits until the disconnect has run
     * after every request queued before it, also for other domains, because the client may quit right after. Every
     * request on the queue therefore needs a timeout and must never wait for the main thread.
     */
    static void cancelQueuedRequestsAndDisconnect(const QString &identifier, const QString &message)
    {
        if (const auto cancelled = _queuedRequestsCancelled.take(identifier)) {
            *cancelled = true;
        }
        dispatch_sync(requestQueue(), ^{
            if (const auto domain = domainWithIdentifier(identifier)) {
                disconnect(domain, message);
            }
        });
    }

    // MARK: - Higher Level Domain Management

    /**
     * @brief Reconnect all existing file provider domains.
     */
    void reconnectAll()
    {
        qCInfo(lcMacFileProviderDomainManager) << "Attempt to reconnect all domains...";
        const auto domains = getDomains();

        for (NSFileProviderDomain *const domain : domains) {
            const auto state = AccountManager::instance()->accountFromFileProviderDomainIdentifier(QString::fromNSString(domain.identifier));
            if (state && state->account()->fileProviderDomainNeedsReset()) {
                continue;
            }
            reconnect(domain);
        }

        qCInfo(lcMacFileProviderDomainManager) << "Finished reconnecting all domains.";
    }

    /**
     * @brief Update every registered domain's display name to match its account's `shortcutName()`.
     *
     * Walks every registered `NSFileProviderDomain`, looks up its owning account, and if the
     * domain's `displayName` differs from `account->shortcutName()` re-registers the domain
     * in place by calling `addDomain:` again with the same identifier. macOS replaces the
     * registration, keeping the on-disk data intact.
     */
    void reconcileDomainDisplayNames()
    {
        qCInfo(lcMacFileProviderDomainManager) << "Reconciling file provider domain display names...";

        const auto domains = getDomains();
        const auto accountManager = AccountManager::instance();

        for (NSFileProviderDomain * const domain : domains) {
            const auto domainId = QString::fromNSString(domain.identifier);
            const auto accountState = accountManager->accountFromFileProviderDomainIdentifier(domainId);

            if (!accountState || !accountState->account()) {
                // Orphan domain — not owned by any current account. `removeOrphanedDomains()`
                // in the settings controller is responsible for cleanup; nothing to do here.
                continue;
            }

            const auto currentDisplayName = QString::fromNSString(domain.displayName);
            const auto desiredDisplayName = accountState->account()->shortcutName();

            if (currentDisplayName == desiredDisplayName) {
                continue;
            }

            qCInfo(lcMacFileProviderDomainManager) << "Updating display name for domain"
                                                   << domainId
                                                   << "from" << currentDisplayName
                                                   << "to" << desiredDisplayName;

            NSFileProviderDomain * const updatedDomain = [[NSFileProviderDomain alloc] initWithIdentifier:domain.identifier displayName:desiredDisplayName.toNSString()];
            updatedDomain.supportsSyncingTrash = YES;
            addDomain(updatedDomain);
        }

        qCInfo(lcMacFileProviderDomainManager) << "Finished reconciling file provider domain display names.";
    }

    /**
     * @brief Remove all file provider domains one by one and also their associated data.
     */
    bool removeAllDomains()
    {
        qCInfo(lcMacFileProviderDomainManager) << "Removing and wiping all domains...";
        auto success = false;
        const auto domains = getDomains(&success);
        if (!success) {
            return false;
        }
        for (NSFileProviderDomain * const domain : domains) {
            if (!removeDomain(domain).has_value()) {
                success = false;
            }
        }
        return success;
    }

    // MARK: - Legacy

    QString addFileProviderDomain(const AccountState * const accountState)
    {
        Q_ASSERT(accountState);
        const auto account = accountState->account();
        Q_ASSERT(account);

        const auto accountId = account->userIdAtHostWithPort();
        const auto existingDomainId = account->fileProviderDomainIdentifier();
        // Use `<server>[:port] - <user>` ordering so the trailing token is the user. This avoids
        // LaunchServices treating the file provider root folder as a bundle when the server's TLD
        // matches a recognised package extension like ".app" (see issues #7979 / #9684).
        // Domains registered with a stale display name (e.g. the legacy U+2024-escaped form, or
        // a name from before `prettyName()` was updated) are normalised on launch by
        // `reconcileDomainDisplayNames()`.
        const auto identifier = registerDomain(accountId, account->shortcutName(), existingDomainId);
        if (!identifier.isEmpty()) {
            AccountManager::instance()->setFileProviderDomainIdentifier(accountId, identifier);
        }
        return identifier;
    }

    QString registerDomain(const QString &accountId, const QString &domainDisplayName, const QString &existingDomainId)
    {
        const auto pendingDomainId = _pendingAddIdentifiers.value(accountId);
        auto discoverySucceeded = false;
        const auto domains = getDomains(&discoverySucceeded);
        if (!discoverySucceeded) {
            return {};
        }
        for (const auto &identifier : {existingDomainId, pendingDomainId}) {
            if (identifier.isEmpty()) {
                continue;
            }
            for (NSFileProviderDomain *const domain : domains) {
                if (identifier == QString::fromNSString(domain.identifier)) {
                    _pendingAddIdentifiers.remove(accountId);
                    return identifier;
                }
            }
        }

        auto domainId = pendingDomainId;
        if (domainId.isEmpty()) {
            domainId = QUuid::createUuid().toString(QUuid::WithoutBraces);
        }
        // Keep retries on the same identifier: a timed-out add may still succeed later.
        _pendingAddIdentifiers.insert(accountId, domainId);
        NSFileProviderDomain * const domain = [[NSFileProviderDomain alloc] initWithIdentifier:domainId.toNSString() displayName:domainDisplayName.toNSString()];
        domain.supportsSyncingTrash = YES;

        if (!addDomain(domain)) {
            qCWarning(lcMacFileProviderDomainManager) << "Failed to add file provider domain for account"
                                                      << accountId
                                                      << "- not persisting domain identifier.";
            return {};
        }

        _pendingAddIdentifiers.remove(accountId);

        return domainId;
    }

    bool removeFileProviderDomainData(NSString *const domainIdentifier)
    {
        const auto qDomainIdentifier = QString::fromNSString(domainIdentifier);

        // A missing domain only has its saved identifier to locate its support directory.
        if (qDomainIdentifier.isEmpty() || qDomainIdentifier.contains(u'/') || qDomainIdentifier == QLatin1StringView(".")
            || qDomainIdentifier == QLatin1StringView("..")) {
            return false;
        }
        auto supportDirectory = FileProviderUtils::fileProviderDomainSupportDirectory(qDomainIdentifier);
        if (QFileInfo(supportDirectory.path()).isSymLink()) {
            return false;
        }
        if (supportDirectory.exists()) {
            qCInfo(lcMacFileProviderDomainManager) << "Removing support directory at" << supportDirectory.path();
            return supportDirectory.removeRecursively();
        } else {
            qCInfo(lcMacFileProviderDomainManager) << "Due to lack of existence, not removing support directory at" << supportDirectory.path();
        }
        return true;
    }

private:
    static dispatch_queue_t requestQueue()
    {
        static const auto queue = dispatch_queue_create(APPLICATION_REV_DOMAIN ".FileProviderDomainManager", DISPATCH_QUEUE_SERIAL);
        return queue;
    }

    // By domain identifier, the flag that cancels the requests queued for the domain so far. Only used on the main thread.
    static inline QHash<QString, std::shared_ptr<std::atomic_bool>> _queuedRequestsCancelled;

    QHash<QString, QString> _pendingAddIdentifiers;
};

// MARK: -

FileProviderDomainManager::FileProviderDomainManager(QObject * const parent)
    : QObject(parent)
{
    qCDebug(lcMacFileProviderDomainManager) << "Initializing...";

    d.reset(new FileProviderDomainManager::MacImplementation());
}

FileProviderDomainManager::~FileProviderDomainManager() = default;

NSFileProviderDomain *FileProviderDomainManager::domainForAccount(const Account *account) const
{
    if (!d || !account) {
        return nil;
    }

    const auto identifier = account->fileProviderDomainIdentifier();

    if (identifier.isEmpty()) {
        return nil;
    }

    return d->domainWithIdentifier(identifier);
}

void FileProviderDomainManager::start()
{
    qCDebug(lcMacFileProviderDomainManager) << "Starting...";

    ConfigFile cfg;

    // If an account is deleted from the client, accountSyncConnectionRemoved will be
    // emitted first. So we treat accountRemoved as only being relevant to client
    // shutdowns.
    connect(AccountManager::instance(), &AccountManager::accountSyncConnectionRemoved, this, [this](const AccountState *state) {
        if (!state->account()->remoteWipeCleanupComplete()) {
            removeDomainByAccount(state);
        }
    });

    connect(AccountManager::instance(), &AccountManager::accountRemoved, this, [this](const AccountState *const accountState) {
        if (accountState->account()->remoteWipeCleanupComplete()) {
            return;
        }
        const auto trReason = tr("%1 application has been closed. Reopen to reconnect.").arg(APPLICATION_NAME);
        disconnectFileProviderDomainForAccount(accountState, trReason);
    });

    // Disconnect the domain when something changes regarding authentication. Watch every account, not only the
    // ones whose domain is added in this session, so domains that already exist at startup are covered too.
    const auto watchAccountState = [this](const AccountState *const accountState) {
        connect(accountState, &AccountState::stateChanged, this, [this, accountState] {
            slotAccountStateChanged(accountState);
        });
        connect(accountState, &AccountState::fileProviderBindingValidated, this, [accountState] {
            const auto account = accountState->account();
            if (account->fileProviderDomainNeedsReset()) {
                FileProviderSettingsController::instance()->resetVfsForAccount(account->fileProviderDomainIdentifier());
            }
        });
    };
    for (const auto &accountState : AccountManager::instance()->accounts()) {
        watchAccountState(accountState.data());
    }
    connect(AccountManager::instance(), &AccountManager::accountAdded, this, watchAccountState);

    qCDebug(lcMacFileProviderDomainManager) << "Completed start.";
}

QList<NSFileProviderDomain *> FileProviderDomainManager::getDomains(bool *success) const
{
    if (!d) {
        if (success) {
            *success = false;
        }
        return {};
    }

    return d->getDomains(success);
}

bool FileProviderDomainManager::removeAllDomains()
{
    return d && d->removeAllDomains();
}

void FileProviderDomainManager::reconnectAll()
{
    if (!d) {
        return;
    }

    d->reconnectAll();
}

void FileProviderDomainManager::reconcileDomainDisplayNames()
{
    if (!d) {
        return;
    }

    d->reconcileDomainDisplayNames();
}

std::optional<QString> FileProviderDomainManager::removeDomain(NSFileProviderDomain *domain)
{
    if (!d || !domain) {
        return {};
    }

    return d->removeDomain(domain);
}

QString FileProviderDomainManager::addDomainForAccount(const AccountState * const accountState)
{
    if (!d) {
        return {};
    }

    Q_ASSERT(accountState);
    Q_ASSERT(accountState->account());

    return d->addFileProviderDomain(accountState);
}

QString FileProviderDomainManager::addReplacementDomain(const QString &previousIdentifier, const QString &displayName)
{
    return d->registerDomain(previousIdentifier, displayName, {});
}

void FileProviderDomainManager::signalEnumeratorChanged(const Account * const account)
{
    if (!d) {
        return;
    }

    Q_ASSERT(account);
    NSFileProviderDomain * const domain = domainForAccount(account);

    if (!domain) {
        return;
    }

    d->signalEnumerator(domain);
}

QString FileProviderDomainManager::userVisibleUrlForDomainIdentifier(const QString &domainIdentifier) const
{
    if (!d || domainIdentifier.isEmpty()) {
        return {};
    }

    const auto domains = d->getDomains();

    for (NSFileProviderDomain * const domain : domains) {
        if (domainIdentifier == QString::fromNSString(domain.identifier)) {
            return d->getUserVisibleUrlForDomain(domain);
        }
    }

    qCWarning(lcMacFileProviderDomainManager) << "No file provider domain found with identifier"
                                              << domainIdentifier;
    return {};
}

void FileProviderDomainManager::openFileViewerForDomainIdentifier(const QString &domainIdentifier) const
{
    const auto url = userVisibleUrlForDomainIdentifier(domainIdentifier);

    if (url.isEmpty()) {
        return;
    }

    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:url.toNSString()]]];
}

void FileProviderDomainManager::clearInsufficientQuotaErrorAndEnumerate(const QString &domainIdentifier) const
{
    if (!d || domainIdentifier.isEmpty()) {
        return;
    }

    NSFileProviderDomain *targetDomain = nil;

    for (NSFileProviderDomain * const domain : d->getDomains()) {
        if (domainIdentifier == QString::fromNSString(domain.identifier)) {
            targetDomain = domain;
            break;
        }
    }

    if (!targetDomain) {
        qCWarning(lcMacFileProviderDomainManager) << "No file provider domain found with identifier"
                                                  << domainIdentifier
                                                  << "— cannot clear insufficient-quota error.";
        return;
    }

    NSFileProviderManager * const manager = [NSFileProviderManager managerForDomain:targetDomain];

    if (!manager) {
        qCWarning(lcMacFileProviderDomainManager) << "No NSFileProviderManager for domain"
                                                  << domainIdentifier
                                                  << "— cannot clear insufficient-quota error.";
        return;
    }

    NSError * const insufficientQuotaError = [NSError errorWithDomain:NSFileProviderErrorDomain
                                                                 code:NSFileProviderErrorInsufficientQuota
                                                             userInfo:nil];

    qCInfo(lcMacFileProviderDomainManager) << "Clearing insufficient-quota error and signalling working-set enumerator for domain"
                                           << domainIdentifier;

    // Per Apple's documentation for `signalErrorResolved(_:completionHandler:)`, calling it
    // tells the system that the previously-returned error no longer applies; the system may
    // then retry the failed operation. Signalling the working set enumerator afterwards
    // nudges the system to actually re-evaluate pending non-uploaded items, mirroring the
    // pattern already used for `.notAuthenticated` in `FileProviderExtension.swift`.
    [manager signalErrorResolved:insufficientQuotaError completionHandler:^(NSError * const resolveError) {
        if (resolveError) {
            qCWarning(lcMacFileProviderDomainManager) << "Failed to clear insufficient-quota error for domain"
                                                      << domainIdentifier
                                                      << ":" << QString::fromNSString(resolveError.localizedDescription);
        }
        
        [manager signalEnumeratorForContainerItemIdentifier:NSFileProviderWorkingSetContainerItemIdentifier
                                          completionHandler:^(NSError * const enumerateError) {
            if (enumerateError) {
                qCWarning(lcMacFileProviderDomainManager) << "Failed to signal working-set enumerator for domain"
                                                          << domainIdentifier
                                                          << ":" << QString::fromNSString(enumerateError.localizedDescription);
            }
        }];
    }];
}

void FileProviderDomainManager::slotHandleFileIdsChanged(const OCC::Account * const account, const QList<qint64> &fileIds)
{
    if (!d || !account) {
        return;
    }

    qCInfo(lcMacFileProviderDomainManager) << "Received file ID changes for account"
                                            << account->displayName();

    NSFileProviderDomain * const domain = domainForAccount(account);

    if (!domain) {
        qCWarning(lcMacFileProviderDomainManager) << "No domain found for account"
                                                   << account->displayName();
        return;
    }

    const auto fileProvider = FileProvider::instance();
    const auto xpc = fileProvider ? fileProvider->xpc() : nullptr;
    const auto domainIdentifier = QString::fromNSString(domain.identifier);

    if (xpc && xpc->processFileIdsChanged(domainIdentifier, fileIds)) {
        return;
    }

    qCWarning(lcMacFileProviderDomainManager) << "Could not forward file ID changes to domain"
                                               << domainIdentifier
                                               << "refreshing without filtering.";
    d->signalEnumerator(domain);
}

std::optional<QString> FileProviderDomainManager::removeDomainByAccount(const AccountState *const accountState)
{
    Q_ASSERT(accountState);
    const auto account = accountState->account();
    return account ? removeAccountDomain(account->fileProviderDomainIdentifier(), false) : std::nullopt;
}

bool FileProviderDomainManager::removeDomainByIdentifier(const QString &domainIdentifier, PreservedDataHandler onPreservedData)
{
    return removeAccountDomain(domainIdentifier, false, std::move(onPreservedData)).has_value();
}

bool FileProviderDomainManager::wipeDomainForAccount(const AccountState *accountState)
{
    Q_ASSERT(accountState);
    const auto account = accountState->account();
    if (!account) {
        return false;
    }
    const auto result = removeAccountDomain(account->fileProviderDomainIdentifier(), true);
    return result && result->isEmpty();
}

std::optional<QString> FileProviderDomainManager::removeAccountDomain(const QString &domainIdentifier, bool wipe, PreservedDataHandler onPreservedData)
{
    if (!d) {
        return std::nullopt;
    }
    if (domainIdentifier.isEmpty()) {
        return QString{};
    }

    auto success = false;
    const auto domains = d->getDomains(&success);
    if (!success) {
        return std::nullopt;
    }
    for (NSFileProviderDomain *const domain : domains) {
        if (domainIdentifier == QString::fromNSString(domain.identifier)) {
            return d->removeDomain(domain, wipe, std::move(onPreservedData));
        }
    }
    if (wipe && !d->removeFileProviderDomainData(domainIdentifier.toNSString())) {
        return std::nullopt;
    }
    return QString{};
}

void FileProviderDomainManager::disconnectFileProviderDomainForAccount(const AccountState * const accountState, const QString &reason)
{
    if (!d) {
        return;
    }

    Q_ASSERT(accountState);
    const auto account = accountState->account();
    Q_ASSERT(account);
    const auto domainIdentifier = account->fileProviderDomainIdentifier();

    if (domainIdentifier.isEmpty()) {
        return;
    }

    MacImplementation::cancelQueuedRequestsAndDisconnect(domainIdentifier, reason);
}

void FileProviderDomainManager::slotAccountStateChanged(const AccountState * const accountState)
{
    if (!d) {
        return;
    }

    Q_ASSERT(accountState);
    const auto state = accountState->state();

    qCDebug(lcMacFileProviderDomainManager) << "Account state changed for account:"
                                            << accountState->account()->displayName()
                                            << "changing connection status of file provider domain.";

    const auto account = accountState->account();
    const auto domainIdentifier = account->fileProviderDomainIdentifier();
    if (domainIdentifier.isEmpty()) {
        return;
    }

    switch(state) {
    case AccountState::Disconnected:
    case AccountState::ConfigurationError:
    case AccountState::NetworkError:
    case AccountState::ServiceUnavailable:
    case AccountState::MaintenanceMode:
        // Do nothing, File Provider will by itself figure out connection issue
        break;
    case AccountState::SignedOut:
    case AccountState::AskingCredentials:
    case AccountState::RedirectDetected:
    case AccountState::NeedToSignTermsOfService:
    {
        // Disconnect File Provider domain while unauthenticated
        const auto trReason = tr("This account is not authenticated. Please check your account state in the %1 application.").arg(APPLICATION_NAME);
        MacImplementation::queueRequest(domainIdentifier, ^(NSFileProviderDomain *domain) { MacImplementation::disconnect(domain, trReason); });
        break;
    }
    case AccountState::Connected:
        // Provide credentials
        if (account->fileProviderDomainNeedsReset()) {
            break;
        }
        MacImplementation::queueRequest(domainIdentifier, ^(NSFileProviderDomain *domain) { MacImplementation::reconnect(domain); });
        break;
    }
}

} // namespace Mac

} // namespace OCC
