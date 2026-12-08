/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ncshareextensioncredentialprovider.h"

#include "account.h"
#include "clientproxy.h"
#include "common/utility.h"
#include "configfile.h"
#include "creds/abstractcredentials.h"
#include "theme.h"

#import <CFNetwork/CFNetwork.h>

#include <QCoreApplication>
#include <QHash>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QPointer>
#include <QUuid>

#include <tuple>
#include <utility>

using namespace Qt::StringLiterals;

namespace
{

using AccountSelection = std::tuple<QPointer<OCC::AccountState>, QUrl, QString>;

bool supportsShareExtension(const OCC::AccountPtr &account)
{
    if (!account || account->isPublicShareLink()) {
        return false;
    }

    const auto url = account->url();
    if (url.scheme() != "https"_L1 || url.host().isEmpty() || !url.userInfo().isEmpty() || url.hasQuery() || url.hasFragment()) {
        return false;
    }

    const auto credentials = account->credentials();
    return credentials && (credentials->authType() == "webflow"_L1 || credentials->authType() == "http"_L1);
}

bool hasShareCredentials(const OCC::AccountPtr &account)
{
    const auto credentials = account->credentials();
    return credentials->ready() && !credentials->user().isEmpty() && !credentials->password().isEmpty() && !account->davUser().isEmpty();
}

bool mayUseSystemProxy(id settings)
{
    if ([settings isKindOfClass:NSDictionary.class]) {
        const auto dictionary = static_cast<NSDictionary *>(settings);
        NSArray<NSString *> *const flags = @[
            (__bridge NSString *)kCFNetworkProxiesHTTPEnable,
            (__bridge NSString *)kCFNetworkProxiesHTTPSEnable,
            (__bridge NSString *)kCFNetworkProxiesSOCKSEnable,
            (__bridge NSString *)kCFNetworkProxiesProxyAutoConfigEnable,
            (__bridge NSString *)kCFNetworkProxiesProxyAutoDiscoveryEnable,
        ];
        for (NSString *flag in flags) {
            id value = dictionary[flag];
            if ([value respondsToSelector:@selector(boolValue)] && [value boolValue]) {
                return true;
            }
        }
        settings = dictionary.allValues;
    }
    if ([settings isKindOfClass:NSArray.class]) {
        for (id value in static_cast<NSArray *>(settings)) {
            if (mayUseSystemProxy(value)) {
                return true;
            }
        }
    }
    return false;
}

QString unavailableTransportReason(const OCC::Account &account, NSDictionary *_Nullable (^_Nullable systemProxySettings)(void))
{
    const auto mode = OCC::ClientProxy::accountProxyMode(account);
    if (mode != OCC::ClientProxy::AccountProxyMode::SystemProxy) {
        const auto config = OCC::ConfigFile();
        const auto accountProxy = mode == OCC::ClientProxy::AccountProxyMode::AccountProxy;
        const auto type = accountProxy ? account.proxyType() : QNetworkProxy::applicationProxy().type();
        const auto managed = accountProxy ? account.managedProxySettings() : config.managedProxySettings();
        if (type != QNetworkProxy::NoProxy || managed.typeEnforced || (!accountProxy && config.proxyType() != QNetworkProxy::NoProxy)) {
            return u"proxy"_s;
        }

        NSDictionary *const settings = systemProxySettings ? systemProxySettings() : CFBridgingRelease(CFNetworkCopySystemProxySettings());
        if (settings == nil || mayUseSystemProxy(settings)) {
            return u"proxy"_s;
        }
    }

    if (account.credentials()->hasClientCertificate() || !account.sslConfiguration().localCertificate().isNull()) {
        return u"clientCertificate"_s;
    }
    if (!account.approvedCerts().isEmpty()) {
        return u"certificateTrust"_s;
    }
    return {};
}

bool canCreateLink(const OCC::AccountPtr &account)
{
    const auto capabilities = account->capabilities();
    const auto serverAllowsPublicLinks = capabilities.isValid() && capabilities.shareAPI() && capabilities.sharePublicLink();
    return OCC::Theme::instance()->linkSharing() && serverAllowsPublicLinks && !capabilities.sharePublicLinkEnforcePassword();
}

NSData *dataFromJSON(const QJsonDocument &document)
{
    const auto bytes = document.toJson(QJsonDocument::Compact);
    return [NSData dataWithBytes:bytes.constData() length:static_cast<NSUInteger>(bytes.size())];
}

}

@implementation NCShareExtensionCredentialProvider {
    std::function<QList<OCC::AccountStatePtr>()> _accountsProvider;
    NSDictionary *_Nullable (^_systemProxySettings)(void);
    QHash<QString, AccountSelection> _accountIdentifiers;
    NSMutableSet<NSXPCConnection *> *_connections;
    BOOL _active;
}

- (instancetype)initWithAccountsProvider:(std::function<QList<OCC::AccountStatePtr>()>)accountsProvider
                     systemProxySettings:(NSDictionary *_Nullable (^_Nullable)(void))systemProxySettings
{
    self = [super init];
    if (self) {
        _accountsProvider = std::move(accountsProvider);
        _systemProxySettings = [systemProxySettings copy];
        _connections = [[NSMutableSet alloc] init];
        _active = YES;
    }
    return self;
}

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)newConnection
{
    (void)listener;
    @synchronized(self) {
        if (!_active) {
            return NO;
        }

        newConnection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(ShareExtensionCredentialProtocol)];
        newConnection.exportedObject = self;
        __weak NCShareExtensionCredentialProvider *weakSelf = self;
        __weak NSXPCConnection *weakConnection = newConnection;
        newConnection.interruptionHandler = ^{ [weakConnection invalidate]; };
        newConnection.invalidationHandler = ^{
            NCShareExtensionCredentialProvider *provider = weakSelf;
            NSXPCConnection *connection = weakConnection;
            if (provider && connection) {
                @synchronized(provider) {
                    [provider->_connections removeObject:connection];
                }
            }
        };
        [_connections addObject:newConnection];
        [newConnection resume];
        return YES;
    }
}

- (void)invalidate
{
    NSArray<NSXPCConnection *> *connections;
    @synchronized(self) {
        _active = NO;
        connections = _connections.allObjects;
        [_connections removeAllObjects];
    }

    for (NSXPCConnection *connection in connections) {
        [connection invalidate];
    }
}

- (BOOL)isActive
{
    @synchronized(self) {
        return _active;
    }
}

- (void)listAccountsWithReply:(void (^)(NSData *_Nullable data))reply
{
    QMetaObject::invokeMethod(
        QCoreApplication::instance(),
        [self, reply] {
            if (![self isActive]) {
                reply(nil);
                return;
            }

            QJsonArray accounts;
            QHash<QString, AccountSelection> currentIdentifiers;
            auto waitingForAccount = false;
            for (const auto &state : _accountsProvider()) {
                const auto account = state ? state->account() : OCC::AccountPtr();
                if (!supportsShareExtension(account)) {
                    continue;
                }
                if (!state->isConnected() || !hasShareCredentials(account)) {
                    const auto loadingCredentials = state->isConnected() && !account->credentials()->ready();
                    waitingForAccount = waitingForAccount || state->state() == OCC::AccountState::Disconnected || loadingCredentials;
                    continue;
                }

                const AccountSelection selection{state.data(), account->url(), account->davUser()};
                auto identifier = _accountIdentifiers.key(selection);
                if (identifier.isEmpty()) {
                    identifier = QUuid::createUuid().toString(QUuid::WithoutBraces);
                }
                currentIdentifiers.insert(identifier, selection);

                auto displayName = account->displayName();
                const auto path = account->url().path();
                if (!path.isEmpty() && path != "/"_L1) {
                    displayName.append(path);
                }
                accounts.append(QJsonObject{
                    {u"id"_s, identifier},
                    {u"displayName"_s, displayName},
                });
            }
            _accountIdentifiers = std::move(currentIdentifiers);
            reply(accounts.isEmpty() && waitingForAccount ? nil : dataFromJSON(QJsonDocument(accounts)));
        },
        Qt::QueuedConnection);
}

- (void)credentialsForAccountIdentifier:(NSString *)identifier reply:(void (^)(NSData *_Nullable data))reply
{
    QMetaObject::invokeMethod(
        QCoreApplication::instance(),
        [self, identifier, reply] {
            if (![self isActive]) {
                reply(nil);
                return;
            }

            const auto [state, selectedURL, selectedUser] = _accountIdentifiers.value(QString::fromNSString(identifier));
            const auto accounts = _accountsProvider();
            if (!state || !state->isConnected() || !accounts.contains(state.data())) {
                reply(nil);
                return;
            }

            const auto account = state->account();
            if (!supportsShareExtension(account) || !hasShareCredentials(account) || account->url() != selectedURL || account->davUser() != selectedUser) {
                reply(nil);
                return;
            }

            const auto reason = unavailableTransportReason(*account, _systemProxySettings);
            if (!reason.isEmpty()) {
                reply(dataFromJSON(QJsonDocument(QJsonObject{{u"unavailableReason"_s, reason}})));
                return;
            }

            const auto credentials = account->credentials();
            const QJsonObject data{
                {u"serverURL"_s, account->url().toString(QUrl::FullyEncoded)},
                {u"username"_s, credentials->user()},
                {u"userID"_s, account->davUser()},
                {u"password"_s, credentials->password()},
                {u"userAgent"_s, QString::fromUtf8(OCC::Utility::userAgentString())},
                {u"canCreateLink"_s, canCreateLink(account)},
            };
            reply(dataFromJSON(QJsonDocument(data)));
        },
        Qt::QueuedConnection);
}

@end
