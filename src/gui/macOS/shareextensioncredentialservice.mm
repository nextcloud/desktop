/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "shareextensioncredentialservice.h"

#include "accountmanager.h"
#include "config.h"
#include "ncshareextensioncredentialprovider.h"

#include "../../../shell_integration/MacOSX/NextcloudIntegration/ShareExt/ShareExtensionPeerRequirement.h"
#include "../../../shell_integration/MacOSX/NextcloudIntegration/ShareExtensionBroker/ShareExtensionBrokerProtocol.h"

#import <ServiceManagement/ServiceManagement.h>

#include <QGuiApplication>
#include <QLoggingCategory>
#include <QPointer>
#include <QTimer>

static_assert(__has_feature(objc_arc), "Share extension XPC requires ARC.");

namespace OCC::Mac
{

Q_LOGGING_CATEGORY(lcShareExtensionCredentialService, "nextcloud.gui.macos.shareextension.xpc", QtInfoMsg)

namespace
{

constexpr auto retryDelay = std::chrono::seconds(2);
constexpr auto publicationWatchdog = std::chrono::seconds(8);
constexpr auto publicationAttempts = 3;

#ifdef QT_NO_DEBUG
constexpr auto allowDevelopment = NO;
#else
constexpr auto allowDevelopment = YES;
#endif

NSString *brokerIdentifier()
{
    return @DEVELOPMENT_TEAM "." APPLICATION_REV_DOMAIN ".ShareExtensionBroker";
}

bool ensureBrokerRegistered(NSString *identifier)
{
    const auto broker = [SMAppService loginItemServiceWithIdentifier:identifier];
    if (broker.status == SMAppServiceStatusEnabled) {
        return true;
    }
    if (broker.status == SMAppServiceStatusRequiresApproval) {
        qCDebug(lcShareExtensionCredentialService) << "Share Extension broker requires approval in System Settings";
        return false;
    }

    NSError *error = nil;
    if (![broker registerAndReturnError:&error] && error.code != kSMErrorAlreadyRegistered) {
        qCDebug(lcShareExtensionCredentialService) << "Could not register the Share Extension broker:" << error.localizedDescription;
        return false;
    }
    return broker.status == SMAppServiceStatusEnabled;
}

}

class ShareExtensionCredentialService::Private
{
public:
    void closeBrokerConnection()
    {
        connection.interruptionHandler = nil;
        connection.invalidationHandler = nil;
        [connection invalidate];
        connection = nil;
    }

    NSXPCListener *listener = nil;
    NCShareExtensionCredentialProvider *provider = nil;
    NSXPCConnection *connection = nil;
    QTimer retry;
    quint64 attempt = 0;
    int attemptsLeft = publicationAttempts;
    bool published = false;
};

ShareExtensionCredentialService::ShareExtensionCredentialService()
    : d(std::make_unique<Private>())
{
}

ShareExtensionCredentialService::~ShareExtensionCredentialService()
{
    d->closeBrokerConnection();
    [d->listener invalidate];
    [d->provider invalidate];
}

void ShareExtensionCredentialService::start()
{
    if (d->listener) {
        return;
    }

    d->provider = [[NCShareExtensionCredentialProvider alloc] initWithAccountsProvider:[] {
        return AccountManager::instance()->accounts();
    }
                                                                   systemProxySettings:nil];
    d->listener = [NSXPCListener anonymousListener];
    d->listener.delegate = d->provider;
    NSString *const requirement = NCShareExtensionPeerRequirement(@APPLICATION_REV_DOMAIN ".ShareExt", @DEVELOPMENT_TEAM, allowDevelopment);
    [d->listener setConnectionCodeSigningRequirement:requirement];
    [d->listener resume];

    d->retry.setSingleShot(true);
    connect(&d->retry, &QTimer::timeout, this, &ShareExtensionCredentialService::publishEndpoint);
    connect(qGuiApp, &QGuiApplication::applicationStateChanged, this, [this](Qt::ApplicationState state) {
        if (state == Qt::ApplicationActive && !d->published && !d->retry.isActive()) {
            d->attemptsLeft = publicationAttempts;
            publishEndpoint();
        }
    });
    publishEndpoint();
}

void ShareExtensionCredentialService::publishEndpoint()
{
    d->closeBrokerConnection();
    const auto attempt = ++d->attempt;
    if (d->attemptsLeft == 0) {
        qCWarning(lcShareExtensionCredentialService) << "Could not publish the Share Extension credential endpoint";
        return;
    }
    --d->attemptsLeft;

    NSString *const identifier = brokerIdentifier();
    if (!ensureBrokerRegistered(identifier)) {
        d->retry.start(retryDelay);
        return;
    }

    const auto connection = [[NSXPCConnection alloc] initWithMachServiceName:identifier options:0];
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(ShareExtensionBrokerProtocol)];
    [connection setCodeSigningRequirement:NCShareExtensionPeerRequirement(identifier, @DEVELOPMENT_TEAM, allowDevelopment)];

    const QPointer<ShareExtensionCredentialService> self(this);
    const auto finished = ^(BOOL published) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self) {
                self->publicationFinished(attempt, published);
            }
        });
    };
    connection.interruptionHandler = ^{ finished(NO); };
    connection.invalidationHandler = ^{ finished(NO); };
    d->connection = connection;
    d->retry.start(publicationWatchdog);
    [connection resume];

    id<ShareExtensionBrokerProtocol> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        qCDebug(lcShareExtensionCredentialService) << "Share Extension broker connection failed:" << error.localizedDescription;
        finished(NO);
    }];
    [broker publishShareExtensionEndpoint:d->listener.endpoint reply:finished];
}

void ShareExtensionCredentialService::publicationFinished(quint64 attempt, bool published)
{
    if (attempt != d->attempt) {
        return;
    }
    d->published = published;
    if (published) {
        d->attemptsLeft = publicationAttempts;
        d->retry.stop();
    } else {
        ++d->attempt;
        d->retry.start(retryDelay);
    }
}

}
