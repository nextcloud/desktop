/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "findersyncxpc.h"
#include "version.h"

#import <Foundation/Foundation.h>
#import "../../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncProtocol.h"
#import "../../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncAppProtocol.h"
#import "../../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncBrokerProtocol.h"

#include <QLoggingCategory>
#include <QMetaObject>
#include <QPointer>
#include <QTimer>

#include "findersyncbrokeridentity.h"
#include "findersyncbrokerregistrar.h"
#include "findersyncservice.h"

static_assert(__has_feature(objc_arc), "FinderSync XPC requires ARC.");

namespace OCC::Mac {

Q_LOGGING_CATEGORY(lcFinderSyncXPC, "nextcloud.gui.macos.findersync.xpc", QtInfoMsg)

namespace {
    //! How long to wait for evidence that a publish arrived before treating silence as failure.
    //! Covers a launchd cold start of the login item plus the broker's own 5 s self-check, so a
    //! slow first launch does not spend the recovery budget.
    constexpr int kBrokerPublishWatchdogMs = 15000;

    //! Pacing between publish attempts once a failure has been reported explicitly.
    constexpr int kBrokerPublishRetryMs = 2000;

    //! How long quitting waits for the broker to confirm it will not relaunch us.
    constexpr int kRelaunchDisarmTimeoutMs = 1000;
}

} // namespace OCC::Mac

/**
 * @brief NSXPCListener delegate that accepts connections from FinderSync extensions.
 */
@interface FinderSyncXPCListenerDelegate : NSObject<NSXPCListenerDelegate>
@property (nonatomic, assign) OCC::Mac::FinderSyncXPC *finderSyncXPC;
@property (nonatomic, assign) OCC::Mac::FinderSyncService *service;
@property (nonatomic, assign) NSUInteger connectionCounter;
@end

@implementation FinderSyncXPCListenerDelegate {
    QPointer<OCC::Mac::FinderSyncService> _service;
}

- (OCC::Mac::FinderSyncService *)service
{
    return _service.data();
}

- (void)setService:(OCC::Mac::FinderSyncService *)service
{
    _service = service;
}

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)newConnection
{
    qCInfo(OCC::Mac::lcFinderSyncXPC) << "FinderSync extension attempting to connect via XPC";

    if (!_service) {
        qCWarning(OCC::Mac::lcFinderSyncXPC) << "No FinderSyncService available, rejecting connection";
        return NO;
    }

    // Peer authentication is not done here. The requirement is installed once on the listener
    // with -setConnectionCodeSigningRequirement:, so XPC rejects connections that fail it
    // before this delegate is ever called.
    //
    // This replaced a hand-rolled check that read the peer's team identifier via
    // kSecGuestAttributePid. That was wrong twice over: it resolved the peer by process
    // identifier, which is recycled — a peer could exit between the lookup and the check and
    // be replaced at the same PID by a different, legitimately signed binary — and its
    // expected-team lookup read a TeamIdentifierPrefix key that the CMake-generated
    // Info.plist does not contain, so every locally built client fell into the
    // "cannot determine team ID, rejecting for safety" branch and refused all connections.

    // Configure the connection
    newConnection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(FinderSyncAppProtocol)];
    newConnection.exportedObject = (__bridge id)_service->delegate();

    newConnection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(FinderSyncProtocol)];

    // Set up interruption and invalidation handlers
    // The connection owns these handlers, so they must not keep the connection alive.
    __weak NSXPCConnection *blockConnection = newConnection;
    const auto owner = QPointer<OCC::Mac::FinderSyncXPC>(_finderSyncXPC);
    newConnection.interruptionHandler = ^{
        qCWarning(OCC::Mac::lcFinderSyncXPC) << "FinderSync XPC connection interrupted";
        const auto connection = blockConnection;
        [connection invalidate];
    };

    newConnection.invalidationHandler = ^{
        qCInfo(OCC::Mac::lcFinderSyncXPC) << "FinderSync XPC connection invalidated";
        const auto connection = blockConnection;
        if (owner && connection) {
            // Clean up the connection from our tracking
            owner->removeExtensionProxy((__bridge_retained void *)connection);
        }
    };

    // Resume the connection
    [newConnection resume];
    qCDebug(OCC::Mac::lcFinderSyncXPC) << "FinderSync XPC connection resumed";

    // Store the connection proxy
    id<FinderSyncProtocol> proxy = [newConnection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        qCWarning(OCC::Mac::lcFinderSyncXPC) << "Error getting remote FinderSync proxy:"
                                             << QString::fromNSString(error.localizedDescription);
    }];

    if (proxy && _finderSyncXPC) {
        // Generate a unique connection ID
        self.connectionCounter++;
        QString connectionId = QStringLiteral("FinderSyncConnection_%1").arg(self.connectionCounter);

        qCInfo(OCC::Mac::lcFinderSyncXPC) << "Storing FinderSync extension proxy with ID:" << connectionId;

        // The opaque fields each own one reference until removal or teardown.
        _finderSyncXPC->storeExtensionProxy(connectionId, (__bridge_retained void *)proxy, (__bridge_retained void *)newConnection);
    }

    qCInfo(OCC::Mac::lcFinderSyncXPC) << "FinderSync XPC connection accepted and configured";
    return YES;
}

@end

namespace OCC::Mac {

FinderSyncXPC::FinderSyncXPC(QObject *parent)
    : QObject(parent)
{
    qCInfo(lcFinderSyncXPC) << "FinderSyncXPC initializing";
}

FinderSyncXPC::~FinderSyncXPC()
{
    qCInfo(lcFinderSyncXPC) << "FinderSyncXPC destroying";

    if (_listenerDelegate) {
        auto delegate = (__bridge FinderSyncXPCListenerDelegate *)_listenerDelegate;
        delegate.finderSyncXPC = nullptr;
        delegate.service = nullptr;
    }
    if (_listener) {
        NSXPCListener *listener = (__bridge_transfer NSXPCListener *)_listener;
        listener.delegate = nil;
        [listener invalidate];
        _listener = nullptr;
    }

    QHash<QString, void *> proxies;
    QHash<void *, QString> connections;
    {
        QMutexLocker locker(&_proxiesMutex);
        proxies.swap(_extensionProxies);
        connections.swap(_connectionToId);
    }
    // Clear handlers before invalidating; they can otherwise re-enter this object during teardown.
    for (auto it = connections.constBegin(); it != connections.constEnd(); ++it) {
        NSXPCConnection *connection = (__bridge_transfer NSXPCConnection *)it.key();
        connection.interruptionHandler = nil;
        connection.invalidationHandler = nil;
        [connection invalidate];
    }
    for (auto *proxy : proxies) {
        (void)CFBridgingRelease(proxy);
    }

    // Clear broker handlers and invalidate the connection before this owner is destroyed.
    releaseBrokerConnection();

    // Clean up delegate (retained separately because listener holds weak reference)
    if (_listenerDelegate) {
        (void)CFBridgingRelease(_listenerDelegate);
        _listenerDelegate = nullptr;
    }
}

bool FinderSyncXPC::startListener(Mac::FinderSyncService *service)
{
    qCInfo(lcFinderSyncXPC) << "Starting FinderSync XPC listener";

    // Anonymous, not named. A plain app is not a launchd job and may not advertise a Mach
    // service name; the FinderSyncBroker login item does that for us and hands this endpoint
    // to the extension. An anonymous listener needs no entitlement and cannot fail to
    // activate, because there is no bootstrap name to register.
    NSXPCListener *listener = [NSXPCListener anonymousListener];

    FinderSyncXPCListenerDelegate *delegate = [[FinderSyncXPCListenerDelegate alloc] init];
    delegate.finderSyncXPC = this;
    delegate.service = service;
    delegate.connectionCounter = 0;

    listener.delegate = delegate;

    // Blanket peer authentication, installed before -resume so XPC rejects anything that fails
    // it without our delegate seeing it.
    [listener setConnectionCodeSigningRequirement:Mac::FinderSyncBrokerIdentity::peerRequirement().toNSString()];

    [listener resume];

    _listener = (__bridge_retained void *)listener;

    // Store delegate with retained reference (NSXPCListener holds weak reference to delegate).
    // Without this, delegate would be deallocated immediately after this method returns.
    _listenerDelegate = (__bridge_retained void *)delegate;

    qCInfo(lcFinderSyncXPC) << "Anonymous FinderSync listener created; publishing endpoint to broker"
                            << Mac::FinderSyncBrokerIdentity::brokerServiceName();

    publishEndpointToBroker();

    return true;
}

void FinderSyncXPC::releaseBrokerConnection()
{
    if (!_brokerConnection) {
        return;
    }

    NSXPCConnection *connection = (__bridge_transfer NSXPCConnection *)_brokerConnection;
    _brokerConnection = nullptr;
    _relaunchArmed = false;
    connection.interruptionHandler = nil;
    connection.invalidationHandler = nil;
    [connection invalidate];
}

void FinderSyncXPC::publishEndpointToBroker()
{
    if (!_listener) {
        qCWarning(lcFinderSyncXPC) << "No listener to publish; not contacting the broker";
        return;
    }

    releaseBrokerConnection();

    const QString serviceName = Mac::FinderSyncBrokerIdentity::brokerServiceName();
    NSXPCConnection *connection =
        [[NSXPCConnection alloc] initWithMachServiceName:serviceName.toNSString() options:0];
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(FinderSyncBrokerProtocol)];

    // Authenticate the broker before handing it an endpoint that grants full access to the
    // FinderSync protocol. macOS 13+ API, evaluated by the system against the message's audit
    // token — do not reimplement this from a PID, which is racy.
    [connection setCodeSigningRequirement:Mac::FinderSyncBrokerIdentity::peerRequirement().toNSString()];

    // Captured by value into the blocks below instead of a raw `this`. The interruption and
    // invalidation handlers are cleared by releaseBrokerConnection(), but the proxy error handler
    // further down cannot be, and a block already in flight can outlive this object — dereferencing
    // `this` to reach QMetaObject::invokeMethod would then be undefined before any event is even
    // posted. QPointer is copyable, so an Objective-C++ block captures it correctly.
    //
    // The attempt number scopes each callback to the connection that installed it, so a late
    // failure from a superseded attempt cannot disturb the ladder for its replacement.
    QPointer<FinderSyncXPC> self(this);
    const auto attempt = ++_brokerAttempt;

    connection.interruptionHandler = ^{
        // The broker died. It is a launchd job and will be relaunched on the next lookup, but
        // it comes back with no stored endpoint, so we must publish again.
        if (!self) {
            return;
        }
        QMetaObject::invokeMethod(self, [self, attempt] {
            if (self) {
                self->handlePublishFailure(attempt, QStringLiteral("broker connection interrupted"));
            }
        }, Qt::QueuedConnection);
    };

    connection.invalidationHandler = ^{
        // A Mach name that is absent from the bootstrap namespace produces *invalidation*, not
        // interruption — so this, not the handler above, is the path taken when the login item is
        // not registered. It used to only flip the flag, which is why the client made exactly one
        // publish attempt per run while the extension retried every 8 s forever.
        if (!self) {
            return;
        }
        QMetaObject::invokeMethod(self, [self, attempt] {
            if (self) {
                self->handlePublishFailure(attempt, QStringLiteral("broker connection invalidated"));
            }
        }, Qt::QueuedConnection);
    };

    [connection resume];
    _brokerConnection = (__bridge_retained void *)connection;

    auto listener = (__bridge NSXPCListener *)_listener;

    id<FinderSyncBrokerProtocol> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        // The overwhelmingly common cause is that the login item is not registered yet, or the
        // user switched it off in System Settings. Both leave FinderSync completely inert, so
        // this is an error, not a debug note.
        const auto description = QString::fromNSString(error.localizedDescription);
        if (!self) {
            return;
        }
        QMetaObject::invokeMethod(self, [self, attempt, description] {
            if (self) {
                self->handlePublishFailure(attempt, description);
            }
        }, Qt::QueuedConnection);
    }];

    [broker publishAppEndpoint:listener.endpoint reply:^(uint64_t generation) {
        qCInfo(lcFinderSyncXPC) << "Broker accepted our endpoint, generation" << generation;
        if (!self) {
            return;
        }
        QMetaObject::invokeMethod(self, [self, attempt] {
            // Scoped to the attempt: a success reply that arrives after a newer publish attempt
            // has already started must not mark that newer attempt as done.
            if (self && attempt == self->_brokerAttempt) {
                self->setEndpointPublished(true);
            }
        }, Qt::QueuedConnection);
    }];

    // Nothing above proves the publish arrived. If the name resolves but the broker is wedged, or
    // its listener never activated, no reply and no handler ever comes — so arm the ladder to find
    // out. Generous, because a cold launchd start plus the broker's own 5 s self-check is legitimate
    // startup latency, not a fault.
    scheduleNextPublishAttempt(kBrokerPublishWatchdogMs);

    // Replacing the app bundle does not restart an already-running broker: its Service
    // Management registration survives the upgrade, so launchd keeps the previous binary alive
    // and we would go on talking to last version's broker indefinitely.
    [broker brokerVersionWithReply:^(NSString *version) {
        const auto brokerVersion = QString::fromNSString(version);
        const auto ourVersion = QString::fromLatin1(MIRALL_STRINGIFY(MIRALL_VERSION));

        if (brokerVersion == ourVersion) {
            qCDebug(lcFinderSyncXPC) << "Broker version matches ours:" << brokerVersion;

            // Only a broker of our own version is asked: an older one does not know the message,
            // and an unknown selector invalidates the whole connection.
            if (!self) {
                return;
            }
            QMetaObject::invokeMethod(
                self,
                [self, attempt] {
                    if (self && attempt == self->_brokerAttempt) {
                        self->armRelaunchAfterUnexpectedExit();
                    }
                },
                Qt::QueuedConnection);
            return;
        }

        qCInfo(lcFinderSyncXPC) << "Broker is running version" << brokerVersion << "but we are"
                                << ourVersion << "- restarting it";

        if (!self) {
            return;
        }
        QMetaObject::invokeMethod(self, [self, brokerVersion] {
            if (self) {
                self->requestBrokerRestart(BrokerRestartReason::VersionMismatch, brokerVersion);
            }
        }, Qt::QueuedConnection);
    }];
}

void FinderSyncXPC::armRelaunchAfterUnexpectedExit()
{
    if (!_brokerConnection || _relaunchArmed) {
        return;
    }

    auto connection = (__bridge NSXPCConnection *)_brokerConnection;

    // Connection failures are already handled by the connection's own handlers; a failure here
    // only means we stay unprotected until the next successful publish.
    id<FinderSyncBrokerProtocol> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        qCWarning(lcFinderSyncXPC) << "Could not ask the broker to relaunch us after an unexpected exit:" << QString::fromNSString(error.localizedDescription);
    }];

    _relaunchArmed = true;
    [broker setRelaunchAfterUnexpectedExit:YES reply:^{ qCInfo(lcFinderSyncXPC) << "Broker will relaunch the client if macOS terminates it"; }];
}

void FinderSyncXPC::disarmRelaunchForDeliberateQuit()
{
    if (!_brokerConnection || !_relaunchArmed) {
        return;
    }

    auto connection = (__bridge NSXPCConnection *)_brokerConnection;
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    __block bool confirmed = false;

    id<FinderSyncBrokerProtocol> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        qCWarning(lcFinderSyncXPC) << "Could not tell the broker this quit is deliberate:" << QString::fromNSString(error.localizedDescription);
        dispatch_semaphore_signal(answered);
    }];

    [broker setRelaunchAfterUnexpectedExit:NO
                                     reply:^{
                                         confirmed = true;
                                         dispatch_semaphore_signal(answered);
                                     }];

    // XPC delivers the reply on its own queue, so waiting here on the GUI thread cannot deadlock.
    const auto deadline = dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(kRelaunchDisarmTimeoutMs) * NSEC_PER_MSEC);
    if (dispatch_semaphore_wait(answered, deadline) != 0) {
        qCWarning(lcFinderSyncXPC) << "Broker did not confirm the deliberate quit within" << kRelaunchDisarmTimeoutMs << "ms; it may relaunch the client";
        return;
    }
    if (!confirmed) {
        return;
    }

    _relaunchArmed = false;
    qCInfo(lcFinderSyncXPC) << "Broker confirmed the deliberate quit; it will not relaunch the client";
}

bool FinderSyncXPC::isEndpointPublished() const
{
    QMutexLocker locker(&_proxiesMutex);
    return _endpointPublished;
}

void FinderSyncXPC::setEndpointPublished(bool published)
{
    if (published) {
        // Deliberately before the unchanged-value early return below. A republish that merely
        // re-confirms an already-published endpoint must still stop the timer, otherwise it fires
        // later and starts climbing the ladder against a perfectly healthy channel.
        if (_publishTimer) {
            _publishTimer->stop();
        }
        resetSelfHeal();
    }

    {
        QMutexLocker locker(&_proxiesMutex);
        if (_endpointPublished == published) {
            return;
        }
        _endpointPublished = published;
    }

    Q_EMIT brokerReachableChanged(published);
}

void FinderSyncXPC::resetSelfHeal()
{
    // Only ever called once an endpoint has actually been published. A healthy period earns a
    // fresh budget, so a user who enables the login item in System Settings recovers without
    // restarting the app — while a channel that never works cannot reach any stage twice.
    _selfHealStage = SelfHealStage::Republish;
    _republishAttemptsLeft = 2;
    _brokerRestartSpent = false;
}

void FinderSyncXPC::scheduleNextPublishAttempt(int delayMs)
{
    if (isEndpointPublished()) {
        return;
    }

    if (!_publishTimer) {
        _publishTimer = new QTimer(this);
        _publishTimer->setSingleShot(true);
        connect(_publishTimer, &QTimer::timeout, this, &FinderSyncXPC::advanceSelfHeal);
    }

    _publishTimer->start(delayMs);
}

void FinderSyncXPC::handlePublishFailure(quint64 attempt, const QString &reason)
{
    if (attempt != _brokerAttempt) {
        qCDebug(lcFinderSyncXPC) << "Ignoring failure from superseded publish attempt:" << reason;
        return;
    }

    if (isEndpointPublished()) {
        // A stale handler from a superseded connection. Ignore it rather than tearing down a
        // channel that is currently working.
        qCDebug(lcFinderSyncXPC) << "Ignoring stale broker failure while published:" << reason;
        return;
    }

    setEndpointPublished(false);

    qCWarning(lcFinderSyncXPC) << "Could not publish our endpoint to the FinderSync broker:" << reason;

    // Pace the retry rather than reacting immediately: republishing straight from the invalidation
    // handler of a name that does not exist would spin as fast as XPC can fail.
    scheduleNextPublishAttempt(kBrokerPublishRetryMs);
}

void FinderSyncXPC::advanceSelfHeal()
{
    if (isEndpointPublished()) {
        return;
    }

    switch (_selfHealStage) {
    case SelfHealStage::Republish:
        if (_republishAttemptsLeft > 0) {
            --_republishAttemptsLeft;
            qCInfo(lcFinderSyncXPC) << "Retrying the endpoint publish;" << _republishAttemptsLeft
                                    << "attempt(s) left before touching the login item";
            publishEndpointToBroker();
            return;
        }
        _selfHealStage = SelfHealStage::Register;
        [[fallthrough]];

    case SelfHealStage::Register: {
        const auto status = FinderSyncBrokerRegistrar::status();
        qCInfo(lcFinderSyncXPC) << "Endpoint publish keeps failing; login item is"
                                << FinderSyncBrokerRegistrar::describe(status);

        if (status == FinderSyncBrokerRegistrar::Status::RequiresApproval) {
            // The user's decision. Retrying earns kSMErrorLaunchDeniedByUser, and re-registering
            // could erase their explicit "off", so stop here.
            qCCritical(lcFinderSyncXPC)
                << "FinderSync integration is switched off in System Settings; badges and the "
                   "context menu will not work until it is enabled there";
            _selfHealStage = SelfHealStage::GaveUp;
            return;
        }

        if (status != FinderSyncBrokerRegistrar::Status::Enabled) {
            const auto result = FinderSyncBrokerRegistrar::ensureRegistered();
            _selfHealStage = SelfHealStage::Reregister;

            if (result == FinderSyncBrokerRegistrar::Status::Enabled) {
                publishEndpointToBroker();
                return;
            }

            if (result == FinderSyncBrokerRegistrar::Status::NotFound) {
                // Packaging fault, not a transient one: the bundle is missing or its identifier
                // does not match its wrapper filename. Restarting it cannot help.
                qCCritical(lcFinderSyncXPC)
                    << "The FinderSync login item cannot be resolved, so it will never register; "
                       "this is a packaging fault, not something the app can recover from";
                _selfHealStage = SelfHealStage::GaveUp;
                return;
            }
        }

        // Registered and enabled, yet not serving. Restarting it is the remaining remedy.
        _selfHealStage = SelfHealStage::Reregister;
        [[fallthrough]];
    }

    case SelfHealStage::Reregister:
        _selfHealStage = SelfHealStage::GaveUp;
        requestBrokerRestart(BrokerRestartReason::Unreachable);
        return;

    case SelfHealStage::GaveUp:
        // Reported once already. Only setEndpointPublished(true) revives the ladder.
        return;
    }
}

void FinderSyncXPC::requestBrokerRestart(BrokerRestartReason reason, const QString &brokerVersion)
{
    if (_brokerRestartInFlight) {
        // Registering before a previous unregistration has completed fails with
        // SMAppServiceErrorDomain code 1. Drop rather than queue: whatever the second caller
        // wanted, the restart already in flight will produce it.
        qCDebug(lcFinderSyncXPC) << "Broker restart already in flight; ignoring duplicate request";
        return;
    }

    if (reason == BrokerRestartReason::VersionMismatch && _restartedForBrokerVersion == brokerVersion) {
        // Without this the version check loops: restart, republish, ask the version again, still
        // mismatched, restart… each iteration mutating login item state.
        qCWarning(lcFinderSyncXPC) << "Already restarted the broker for version" << brokerVersion
                                   << "and it came back the same; leaving it alone";
        return;
    }

    if (_brokerRestartSpent) {
        // One restart per healthy period, shared by both reasons: if a restart just happened and
        // did not help, doing it again will not either.
        qCWarning(lcFinderSyncXPC) << "Broker restart budget already spent this session; not "
                                      "restarting the login item again";
        return;
    }

    // Recorded only now that a restart is actually going ahead. Recording it before the budget
    // check would permanently blacklist a version we never actually attempted.
    if (reason == BrokerRestartReason::VersionMismatch) {
        _restartedForBrokerVersion = brokerVersion;
    }

    _brokerRestartSpent = true;
    _brokerRestartInFlight = true;

    QPointer<FinderSyncXPC> self(this);

    FinderSyncBrokerRegistrar::reregisterAsync([self](FinderSyncBrokerRegistrar::Status status) {
        if (!self) {
            return;
        }

        self->_brokerRestartInFlight = false;

        if (status != FinderSyncBrokerRegistrar::Status::Enabled) {
            qCWarning(lcFinderSyncXPC) << "Broker login item is" << FinderSyncBrokerRegistrar::describe(status)
                                       << "after restarting; not publishing again";
            return;
        }

        // The replacement process starts with no stored endpoint.
        self->setEndpointPublished(false);
        self->publishEndpointToBroker();
    });
}

bool FinderSyncXPC::hasActiveConnections() const
{
    QMutexLocker locker(&_proxiesMutex);
    return !_extensionProxies.isEmpty();
}

void FinderSyncXPC::storeExtensionProxy(const QString &connectionId, void *proxy, void *connection)
{
    QMutexLocker locker(&_proxiesMutex);
    _extensionProxies.insert(connectionId, proxy);
    _connectionToId.insert(connection, connectionId);
    qCDebug(lcFinderSyncXPC) << "Stored extension proxy with ID:" << connectionId
                             << "Total connections:" << _extensionProxies.size();

    // Notify Application (on the main thread) so it can push all currently-registered
    // sync folder paths to the newly-connected extension. Must marshal to the owning
    // thread because emitting Qt signals from a non-Qt thread causes thread-affinity issues.
    QMetaObject::invokeMethod(this, &FinderSyncXPC::extensionConnected, Qt::QueuedConnection);
}

void FinderSyncXPC::removeExtensionProxy(void *connection)
{
    // The invalidation callback hands over a temporary reference independently of the map's reference.
    NSXPCConnection *callbackConnection = (__bridge_transfer NSXPCConnection *)connection;
    void *storedProxy = nullptr;
    void *storedConnection = nullptr;
    {
        QMutexLocker locker(&_proxiesMutex);
        const auto it = _connectionToId.find((__bridge void *)callbackConnection);
        if (it == _connectionToId.end()) {
            qCWarning(lcFinderSyncXPC) << "Connection not found in reverse mapping, cannot remove proxy";
            return;
        }

        const auto connectionId = it.value();
        qCInfo(lcFinderSyncXPC) << "Removing extension proxy with ID:" << connectionId;
        storedProxy = _extensionProxies.take(connectionId);
        storedConnection = it.key();
        _connectionToId.erase(it);
        qCDebug(lcFinderSyncXPC) << "Removed extension proxy. Remaining connections:" << _extensionProxies.size();
    }
    // Releasing an XPC object can invoke its handlers, so consume map ownership after unlocking.
    (void)CFBridgingRelease(storedProxy);
    (void)CFBridgingRelease(storedConnection);
}

// Keep proxies alive after releasing the mutex, including when a call triggers invalidation.
QList<void *> FinderSyncXPC::currentProxies() const
{
    QMutexLocker locker(&_proxiesMutex);
    QList<void *> proxies;
    for (auto *proxy : _extensionProxies) {
        proxies.append((__bridge_retained void *)(__bridge id)proxy);
    }
    return proxies;
}

void FinderSyncXPC::registerPath(const QString &path)
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        qCDebug(lcFinderSyncXPC) << "No FinderSync extensions connected, cannot register path:" << path;
        return;
    }

    NSString *nsPath = path.toNSString();
    qCDebug(lcFinderSyncXPC) << "Registering path with" << proxies.size() << "FinderSync extensions:" << path;

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy registerPath:nsPath];
    }
}

void FinderSyncXPC::unregisterPath(const QString &path)
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        qCDebug(lcFinderSyncXPC) << "No FinderSync extensions connected, cannot unregister path:" << path;
        return;
    }

    NSString *nsPath = path.toNSString();
    qCDebug(lcFinderSyncXPC) << "Unregistering path with" << proxies.size() << "FinderSync extensions:" << path;

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy unregisterPath:nsPath];
    }
}

void FinderSyncXPC::updateViewAtPath(const QString &path)
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        return;
    }

    NSString *nsPath = path.toNSString();

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy updateViewAtPath:nsPath];
    }
}

void FinderSyncXPC::setStatusResult(const QString &status, const QString &path)
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        return;
    }

    NSString *nsStatus = status.toNSString();
    NSString *nsPath = path.toNSString();

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy setStatusResult:nsStatus forPath:nsPath];
    }
}

void FinderSyncXPC::setLocalizedString(const QString &key, const QString &value)
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        qCDebug(lcFinderSyncXPC) << "No FinderSync extensions connected, cannot set localized string";
        return;
    }

    NSString *nsKey = key.toNSString();
    NSString *nsValue = value.toNSString();

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy setLocalizedString:nsValue forKey:nsKey];
    }
}

void FinderSyncXPC::resetMenuItems()
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        return;
    }

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy resetMenuItems];
    }
}

void FinderSyncXPC::addMenuItem(const QString &command, const QString &flags, const QString &text)
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        return;
    }

    NSString *nsCommand = command.toNSString();
    NSString *nsFlags = flags.toNSString();
    NSString *nsText = text.toNSString();

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy addMenuItemWithCommand:nsCommand flags:nsFlags text:nsText];
    }
}

void FinderSyncXPC::menuItemsComplete()
{
    const auto proxies = currentProxies();
    if (proxies.isEmpty()) {
        return;
    }

    for (auto *p : proxies) {
        NSObject<FinderSyncProtocol> *proxy = (__bridge_transfer NSObject<FinderSyncProtocol> *)p;
        [proxy menuItemsComplete];
    }
}

} // namespace OCC::Mac
