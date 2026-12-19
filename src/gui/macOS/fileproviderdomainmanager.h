/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QList>
#include <QObject>
#include <functional>
#include <optional>

#include "accountstate.h"

#ifdef __OBJC__
@class NSFileProviderDomain;
#else
struct NSFileProviderDomain;
#endif

namespace OCC {

class Account;

namespace Mac {

class FileProviderDomainManager : public QObject
{
    Q_OBJECT

public:
    explicit FileProviderDomainManager(QObject * const parent = nullptr);
    ~FileProviderDomainManager() override;

    /**
     * @brief Add a new file provider domain for the given account.
     * @return The raw identifier of the added domain as a string.
     */
    QString addDomainForAccount(const OCC::AccountState * const accountState);
    QString addReplacementDomain(const QString &previousIdentifier, const QString &displayName);

    /**
     * @brief Remove all file provider domains managed by this application.
     * @return Whether discovery and every removal completed successfully.
     */
    bool removeAllDomains();

    /**
     * @brief Reconnect all file provider domains.
     */
    void reconnectAll();

    /**
     * @brief Reconcile registered file provider domain display names with the current account state.
     *
     * For every registered domain whose `displayName` no longer matches the owning account's
     * `Account::shortcutName()` (e.g. the legacy U+2024-escaped form left over from the prior
     * fix for #7979, or a stale `prettyName()` snapshot), re-register the domain in place so the
     * macOS-side metadata catches up. Safe to call on every launch — a no-op when names already
     * match.
     */
    void reconcileDomainDisplayNames();

    /**
     * @brief Remove a file provider domain independent from an account.
     * @return The preserved-data path, empty for no data, or nullopt on error or timeout.
     */
    std::optional<QString> removeDomain(NSFileProviderDomain *domain);

    /**
     * @brief Remove the file provider domain for the given account.
     * @return The preserved-data path, empty for no data, or nullopt on error or timeout.
     */
    std::optional<QString> removeDomainByAccount(const OCC::AccountState *const accountState);

    [[nodiscard]] bool wipeDomainForAccount(const OCC::AccountState *accountState);

    /// The system may report preserved files even after the synchronous wait times out.
    using PreservedDataHandler = std::function<void(QString)>;
    [[nodiscard]] bool removeDomainByIdentifier(const QString &domainIdentifier, PreservedDataHandler onPreservedData = {});

    void start();

    /**
     * @brief Get registered domains, setting success to false on error or timeout when provided.
     */
    [[nodiscard]] QList<NSFileProviderDomain *> getDomains(bool *success = nullptr) const;

    NSFileProviderDomain *domainForAccount(const OCC::Account *account) const;

    void signalEnumeratorChanged(const OCC::Account * const account);

    /**
     * @brief Get the user-visible URL for a file provider domain's root container.
     * @param domainIdentifier The identifier of the file provider domain.
     * @return The user-visible URL of the domain's root container, or an empty QString if not found.
     */
    [[nodiscard]] QString userVisibleUrlForDomainIdentifier(const QString &domainIdentifier) const;

    /**
     * @brief Open the system file viewer at the root container of a file provider domain.
     * @param domainIdentifier The identifier of the file provider domain.
     */
    void openFileViewerForDomainIdentifier(const QString &domainIdentifier) const;

    /**
     * @brief Select an item of a file provider domain in Finder, or the domain's root folder when the system no longer has the item locally, as after a
     * failed delete.
     *
     * The root folder is selected rather than opened: the sandbox does not let the app open it.
     *
     * Returns before Finder opens: the lookups are asynchronous because the system may answer slowly while items fail.
     */
    void revealItem(const QString &domainIdentifier, const QString &itemIdentifier) const;

    /**
     * @brief Tell the system that the errors it holds failed items back for no longer apply, then signal an enumeration of the working set so it retries them.
     *
     * Resolves `notAuthenticated`, `insufficientQuota` and `serverUnreachable`, the errors
     * `NSFileProviderManager.signalErrorResolved(_:completionHandler:)` is documented for. Items
     * that failed with another error wait for the system's own retry.
     *
     * @param domainIdentifier The identifier of the affected file provider domain.
     */
    void retryFailedItems(const QString &domainIdentifier) const;

public Q_SLOTS:
    /**
     * @brief Handle file ID changes from push notifications
     * @param account The account for which file IDs changed
     * @param fileIds List of file IDs that have changed
     */
    void slotHandleFileIdsChanged(const OCC::Account *account, const QList<qint64> &fileIds);

private Q_SLOTS:
    void disconnectFileProviderDomainForAccount(const OCC::AccountState * const accountState, const QString &reason);
    void reconnectFileProviderDomainForAccount(const OCC::AccountState * const accountState);
    void slotAccountStateChanged(const OCC::AccountState * const accountState);

private:
    std::optional<QString> removeAccountDomain(const QString &domainIdentifier, bool wipe, PreservedDataHandler onPreservedData = {});
    class MacImplementation;
    std::unique_ptr<MacImplementation> d;
};

} // namespace Mac

} // namespace OCC
