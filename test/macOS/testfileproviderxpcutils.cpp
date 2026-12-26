/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QAbstractButton>
#include <QApplication>
#include <QCoreApplication>
#include <QElapsedTimer>
#include <QEventLoop>
#include <QMessageBox>
#include <QNetworkAccessManager>
#include <QNetworkRequest>
#include <QPointer>
#include <QScopeGuard>
#include <QSettings>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QThread>
#include <QUuid>
#include <QtTest>

#include <atomic>
#include <chrono>
#include <memory>
#include <optional>
#include <thread>

#include "accessmanager.h"
#include "account.h"
#include "accountmanager.h"
#include "configfile.h"
#include "macOS/fileprovider.h"
#include "macOS/fileproviderdomainmanager.h"
#include "macOS/fileprovideritemmetadata.h"
#include "macOS/fileprovidersettingscontroller.h"
#include "macOS/fileproviderutils.h"
#include "macOS/fileproviderutils_mac.h"
#include "macOS/fileproviderxpc_mac_utils.h"
#include "pushnotificationstestutils.h"
#include "testfileprovideritem.h"

#import <AppKit/AppKit.h>
#import <FileProvider/FileProvider.h>
#import <objc/runtime.h>

static_assert(__has_feature(objc_arc), "File Provider XPC utility tests require ARC.");

using namespace Qt::StringLiterals;

namespace
{

constexpr auto backgroundThreadTimeoutMs = 5000;
// How long to watch for a request that must not be sent.
constexpr auto prematureRequestWaitMs = 100;
// How long fileproviderd holds back an answer after the client has started to quit.
constexpr auto replyDuringQuitDelay = std::chrono::milliseconds{500};
constexpr auto passwordDeletionReplyTimeout = std::chrono::seconds{1};
constexpr auto passwordDeletionShortTimeout = std::chrono::milliseconds{50};
constexpr auto latePasswordDeletionReplyDelay = std::chrono::milliseconds{200};
constexpr auto setupTimeoutUpperBoundMs = 7000;
// A failed automatic reset retries 10 times, after 1, 2, 4, 8 and 16 seconds and then every 30 seconds.
constexpr auto resetRetries = 10;
constexpr auto firstResetRetryDelayMs = 1000;
constexpr auto longestResetRetryDelayMs = 30000;
constexpr auto resetRetryDelaysMs = 181000;
NSString *const communicationServiceName = @"com.nextcloud.desktopclient.ClientCommunicationService";
NSString *const movedDomainIdentifier = @"moved-domain";

NSArray<NSFileProviderDomain *> *discoveredDomains = nil;
NSDictionary<NSString *, NSFileProviderManager *> *discoveredManagers = nil;
NSError *domainDiscoveryError = nil;
bool deferDomainDiscovery = false;
bool suppressDomainDiscovery = false;
auto domainManagerLookupCount = 0;
void (^pendingDomainDiscovery)(NSArray<NSFileProviderDomain *> *, NSError *) = nil;
NSError *domainAdditionError = nil;
NSError *removeDomainError = nil;
NSString *failingRemovalDomainIdentifier = nil;
NSMutableArray<NSString *> *removedDomainIdentifiers = nil;
bool deferDomainAddition = false;
bool deferDomainRemoval = false;
void (^pendingDomainAddition)(NSError *) = nil;
void (^pendingDomainRemoval)(NSURL *, NSError *) = nil;
void (^domainAdded)(NSString *) = nil;
NSMutableArray<NSString *> *addedDomainIdentifiers = nil;
NSURL *preservedDataUrl = nil;
auto domainRemovalCount = 0;
std::atomic<NSFileProviderDomainRemovalMode> lastRemovalMode{NSFileProviderDomainRemovalModeRemoveAll};
QStringList revealedPaths;

class OfflineNetworkAccessManager : public OCC::AccessManager
{
protected:
    QNetworkReply *createRequest(Operation, const QNetworkRequest &, QIODevice *) override
    {
        const auto navigationApps = QUrl(uR"(data:application/json,{"ocs":{"meta":{"status":"ok","statuscode":200},"data":[]}})"_s);
        return QNetworkAccessManager::createRequest(GetOperation, QNetworkRequest(navigationApps));
    }
};

class FileProviderTestCredentials : public CredentialsStub
{
public:
    using CredentialsStub::CredentialsStub;

    [[nodiscard]] bool ready() const override
    {
        return true;
    }

    bool stillValid(QNetworkReply *) override
    {
        return true;
    }

    [[nodiscard]] QNetworkAccessManager *createQNAM() const override
    {
        return new OfflineNetworkAccessManager;
    }
};

bool waitForBackgroundThread(std::atomic_bool &completed)
{
    QElapsedTimer timer;
    timer.start();

    while (!completed.load(std::memory_order_acquire) && timer.elapsed() < backgroundThreadTimeoutMs) {
        QCoreApplication::processEvents(QEventLoop::AllEvents, 10);
        QThread::msleep(1);
    }

    return completed.load(std::memory_order_acquire);
}

} // namespace

@interface TestFileProviderService : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSXPCConnection *connection;
@property (nonatomic, strong) NSError *connectionError;
@property (nonatomic, assign) BOOL deferConnectionReply;
@property (nonatomic, assign) BOOL suppressConnectionReply;
@property (nonatomic, copy) void (^pendingConnectionReply)(NSXPCConnection *, NSError *);
- (void)replyToConnectionRequest;
@end

@implementation TestFileProviderService

- (void)getFileProviderConnectionWithCompletionHandler:(void (^)(NSXPCConnection *, NSError *))completionHandler
{
    if (self.suppressConnectionReply) {
        return;
    }

    if (self.deferConnectionReply) {
        self.pendingConnectionReply = completionHandler;
        return;
    }

    completionHandler(self.connection, self.connectionError);
}

- (void)replyToConnectionRequest
{
    self.pendingConnectionReply(self.connection, self.connectionError);
    self.pendingConnectionReply = nil;
}

@end

@interface TestFileProviderManager : NSObject
@property (nonatomic, strong) NSFileProviderService *service;
@property (nonatomic, strong) NSError *serviceError;
@property (nonatomic, assign) BOOL deferServiceReply;
@property (nonatomic, assign) BOOL suppressServiceReply;
@property (nonatomic, assign) BOOL synchronousServiceReply;
@property (nonatomic, copy) void (^pendingServiceReply)(NSFileProviderService *, NSError *);
@property (nonatomic, strong) NSError *requestError;
@property (nonatomic, assign) BOOL deferRequestReply;
@property (nonatomic, copy) void (^pendingRequestReply)(NSError *);
@property (nonatomic, copy) void (^pendingVisibleUrlReply)(NSURL *, NSError *);
@property (nonatomic, strong) NSURL *visibleUrl;
@property (nonatomic, assign) NSUInteger disconnectCount;
@property (nonatomic, assign) NSUInteger reconnectCount;
@property (nonatomic, assign) NSUInteger signalCount;
@property (nonatomic, assign) NSUInteger visibleUrlCount;
@property (nonatomic, copy) NSString *lastItemIdentifier;
@property (nonatomic, copy) NSString *lastDisconnectionReason;
@property (atomic, copy) NSString *lastRequest;
- (void)replyToServiceRequest;
- (void)finishRequestOrDefer:(void (^)(NSError *))completionHandler;
+ (void)getDomainsWithCompletionHandler:(void (^)(NSArray<NSFileProviderDomain *> *, NSError *))completionHandler;
+ (NSFileProviderManager *)managerForDomain:(NSFileProviderDomain *)domain;
+ (void)addDomain:(NSFileProviderDomain *)domain completionHandler:(void (^)(NSError *))completionHandler;
+ (void)removeDomain:(NSFileProviderDomain *)domain
                 mode:(NSFileProviderDomainRemovalMode)mode
    completionHandler:(void (^)(NSURL *, NSError *))completionHandler;
@end

@implementation TestFileProviderManager

- (void)getServiceWithName:(NSFileProviderServiceName)serviceName
            itemIdentifier:(NSFileProviderItemIdentifier)itemIdentifier
         completionHandler:(void (^)(NSFileProviderService *service, NSError *error))completionHandler
{
    if (self.suppressServiceReply) {
        return;
    }

    if (self.deferServiceReply) {
        self.pendingServiceReply = completionHandler;
        return;
    }

    if (self.synchronousServiceReply) {
        completionHandler(self.service, self.serviceError);
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ completionHandler(self.service, self.serviceError); });
}

- (void)replyToServiceRequest
{
    self.pendingServiceReply(self.service, self.serviceError);
    self.pendingServiceReply = nil;
}

+ (void)getDomainsWithCompletionHandler:(void (^)(NSArray<NSFileProviderDomain *> *, NSError *))completionHandler
{
    if (suppressDomainDiscovery) {
        return;
    }

    if (deferDomainDiscovery) {
        pendingDomainDiscovery = [completionHandler copy];
        return;
    }

    completionHandler(discoveredDomains, domainDiscoveryError);
}

+ (NSFileProviderManager *)managerForDomain:(NSFileProviderDomain *)domain
{
    ++domainManagerLookupCount;
    return discoveredManagers[domain.identifier];
}

+ (void)addDomain:(NSFileProviderDomain *)domain completionHandler:(void (^)(NSError *))completionHandler
{
    [addedDomainIdentifiers addObject:domain.identifier];
    if (deferDomainAddition) {
        pendingDomainAddition = [completionHandler copy];
        return;
    }
    if (domainAdditionError == nil && domainAdded != nil) {
        domainAdded(domain.identifier);
    }
    completionHandler(domainAdditionError);
}

+ (void)removeDomain:(NSFileProviderDomain *)domain mode:(NSFileProviderDomainRemovalMode)mode completionHandler:(void (^)(NSURL *, NSError *))completionHandler
{
    ++domainRemovalCount;
    [removedDomainIdentifiers addObject:domain.identifier];
    lastRemovalMode = mode;
    if (deferDomainRemoval) {
        pendingDomainRemoval = [completionHandler copy];
        return;
    }
    const auto fails = failingRemovalDomainIdentifier == nil || [domain.identifier isEqualToString:failingRemovalDomainIdentifier];
    completionHandler(preservedDataUrl, fails ? removeDomainError : nil);
}

- (void)disconnectWithReason:(NSString *)reason
                     options:(NSFileProviderManagerDisconnectionOptions)options
           completionHandler:(void (^)(NSError *))completionHandler
{
    ++_disconnectCount;
    self.lastDisconnectionReason = reason;
    self.lastRequest = NSStringFromSelector(_cmd);
    [self finishRequestOrDefer:completionHandler];
}

- (void)reconnectWithCompletionHandler:(void (^)(NSError *))completionHandler
{
    ++_reconnectCount;
    self.lastRequest = NSStringFromSelector(_cmd);
    [self finishRequestOrDefer:completionHandler];
}

- (void)signalEnumeratorForContainerItemIdentifier:(NSFileProviderItemIdentifier)identifier completionHandler:(void (^)(NSError *))completionHandler
{
    ++_signalCount;
    self.lastItemIdentifier = identifier;
    self.lastRequest = NSStringFromSelector(_cmd);
    [self finishRequestOrDefer:completionHandler];
}

- (void)finishRequestOrDefer:(void (^)(NSError *))completionHandler
{
    if (self.deferRequestReply) {
        self.pendingRequestReply = completionHandler;
        return;
    }
    completionHandler(self.requestError);
}

- (void)getUserVisibleURLForItemIdentifier:(NSFileProviderItemIdentifier)identifier completionHandler:(void (^)(NSURL *, NSError *))completionHandler
{
    ++_visibleUrlCount;
    self.lastItemIdentifier = identifier;
    if (self.deferRequestReply) {
        self.pendingVisibleUrlReply = completionHandler;
        return;
    }
    completionHandler(self.visibleUrl, self.requestError);
}

@end

@interface TestClientCommunicationService : NSObject <ClientCommunicationProtocol>
@property (nonatomic, copy) NSString *domainIdentifier;
@property (nonatomic, copy) NSString *serverUrl;
@property (nonatomic, copy) NSString *userId;
@property (nonatomic, copy) NSString *password;
@property (nonatomic, assign) NSUInteger configurationRequestCount;
@property (nonatomic, copy) NSArray<NSString *> *ignoreList;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, assign) BOOL *deallocatedFlag;
@property (nonatomic, assign) BOOL suppressDomainIdentifierReply;
@property (nonatomic, assign) BOOL busyAfterAccountConfiguration;
@property (nonatomic, assign) BOOL passwordDeletionReply;
@property (nonatomic, assign) BOOL suppressPasswordDeletionReply;
@property (nonatomic, assign) NSTimeInterval passwordDeletionReplyDelay;
@property (atomic, assign) NSUInteger passwordDeletionRequestCount;
@property (atomic, assign) BOOL passwordDeletionReplied;
@end

@implementation TestClientCommunicationService

- (void)getFileProviderDomainIdentifierWithCompletionHandler:(void (^)(NSString *, NSError *))completionHandler
{
    if (self.suppressDomainIdentifierReply) {
        return;
    }

    completionHandler(self.domainIdentifier, self.error);
}

- (void)hasDirtyUserDataWithCompletionHandler:(void (^)(BOOL))completionHandler
{
    completionHandler(NO);
}

- (void)configureAccountWithUser:(NSString *)user
                          userId:(NSString *)userId
                       serverUrl:(NSString *)serverUrl
                        password:(NSString *)password
                       userAgent:(NSString *)userAgent
{
    ++self.configurationRequestCount;
    self.serverUrl = serverUrl;
    self.userId = userId;
    self.password = password;
    self.suppressDomainIdentifierReply = self.busyAfterAccountConfiguration;
}

- (void)removeAccountConfig
{
}

- (void)deletePasswordWithCompletionHandler:(void (^)(BOOL))completionHandler
{
    self.passwordDeletionRequestCount += 1;

    if (self.suppressPasswordDeletionReply) {
        return;
    }

    const auto reply = self.passwordDeletionReply;

    if (self.passwordDeletionReplyDelay > 0) {
        // The copied block retains self and the completion handler until it has run.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(self.passwordDeletionReplyDelay * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                       ^{
                           completionHandler(reply);
                           self.passwordDeletionReplied = YES;
                       });
        return;
    }

    completionHandler(reply);
    self.passwordDeletionReplied = YES;
}

- (void)processFileIdsChanged:(NSArray<NSNumber *> *)fileIds completionHandler:(void (^)(BOOL))completionHandler
{
    completionHandler(NO);
}

- (void)dealloc
{
    if (self.deallocatedFlag != nullptr) {
        *self.deallocatedFlag = YES;
    }
}

@end

@interface TestXPCConnection : NSObject
@property (nonatomic, strong) NSObject<ClientCommunicationProtocol> *remoteService;
@property (nonatomic, assign) BOOL *deallocatedFlag;
@property (nonatomic, copy) dispatch_block_t invalidationObserver;
@property (nonatomic, assign) BOOL invalidated;
@property (nonatomic, assign) BOOL resumed;
@end

@implementation TestXPCConnection

- (void)setExportedInterface:(NSXPCInterface *)exportedInterface
{
}

- (void)setExportedObject:(id)exportedObject
{
}

- (void)setRemoteObjectInterface:(NSXPCInterface *)remoteObjectInterface
{
}

- (void)setInterruptionHandler:(dispatch_block_t)interruptionHandler
{
}

- (void)setInvalidationHandler:(dispatch_block_t)invalidationHandler
{
}

- (void)resume
{
    self.resumed = YES;
}

- (void)invalidate
{
    self.invalidated = YES;
    if (self.invalidationObserver) {
        self.invalidationObserver();
    }
}

- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *))errorHandler
{
    return self.remoteService;
}

- (void)dealloc
{
    if (self.deallocatedFlag != nullptr) {
        *self.deallocatedFlag = YES;
    }
}

@end

@interface TestWorkspace : NSObject
- (void)activateFileViewerSelectingURLs:(NSArray<NSURL *> *)fileURLs;
@end

@implementation TestWorkspace

- (void)activateFileViewerSelectingURLs:(NSArray<NSURL *> *)fileURLs
{
    for (NSURL *const url in fileURLs) {
        revealedPaths.append(QString::fromNSString(url.path));
    }
}

@end

/** Let the manager hand out a connection to a new extension, as fileproviderd does after it restarted the extension. */
static TestClientCommunicationService *serveExtension(TestFileProviderManager *manager, NSString *domainIdentifier = @"registered-domain")
{
    const auto remoteService = [TestClientCommunicationService new];
    remoteService.domainIdentifier = domainIdentifier;
    const auto connection = [TestXPCConnection new];
    connection.remoteService = remoteService;
    const auto service = [TestFileProviderService new];
    service.name = communicationServiceName;
    service.connection = (NSXPCConnection *)connection;
    manager.service = (NSFileProviderService *)service;
    return remoteService;
}

class TestFileProviderXPCUtils : public QObject
{
    Q_OBJECT

private:
    bool domainLookupMocksInstalled = false;
    QTemporaryDir configDirectory;
    QList<OCC::AccountState *> testAccounts;

    OCC::AccountState *addTestAccount(const QString &domainIdentifier = {}, const QUrl &url = QUrl(u"https://cloud.example.test"_s))
    {
        OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        const auto account = OCC::Account::create();
        account->setUrl(url);
        account->setDavUser(u"alice"_s);
        account->setCredentials(new CredentialsStub(u"alice"_s, u"password"_s));
        account->setFileProviderDomainIdentifier(domainIdentifier);
        const auto accountState = OCC::AccountManager::instance()->addAccount(account);
        testAccounts.append(accountState);
        return accountState;
    }

    TestFileProviderManager *installRegisteredDomain(const QString &identifier = u"registered-domain"_s)
    {
        const auto domain = [[NSFileProviderDomain alloc] initWithIdentifier:identifier.toNSString() displayName:@"Test domain"];
        const auto manager = [[TestFileProviderManager alloc] init];
        manager.visibleUrl = [NSURL fileURLWithPath:@"/tmp/test-file-provider-item"];
        discoveredDomains = [[NSArray alloc] initWithObjects:domain, nil];
        discoveredManagers = [[NSDictionary alloc] initWithObjectsAndKeys:(NSFileProviderManager *)manager, domain.identifier, nil];
        return manager;
    }

    void exchangeDomainLookupMocks()
    {
        for (const auto selector : {
                 @selector(getDomainsWithCompletionHandler:), @selector(managerForDomain:), @selector(addDomain:completionHandler:),
                     @selector(removeDomain:mode:completionHandler:)
             }) {
            method_exchangeImplementations(class_getClassMethod(NSFileProviderManager.class, selector),
                                           class_getClassMethod(TestFileProviderManager.class, selector));
        }
    }

    void installDomainLookupMocks()
    {
        exchangeDomainLookupMocks();
        domainLookupMocksInstalled = true;
    }

    // The client's only domain manager belongs to FileProvider, which earlier tests may have created already. Recreate
    // it, so it starts with the accounts that exist now and no older manager reacts to the account as well.
    OCC::Mac::FileProviderDomainManager *restartFileProvider()
    {
        delete OCC::Mac::FileProvider::instance();
        return OCC::Mac::FileProvider::instance()->domainManager();
    }

    // Adds an account in File Provider mode whose domain needs a reset because the server moved its WebDAV root.
    OCC::AccountState *addAccountWithMovedDavRoot()
    {
        installDomainLookupMocks();
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto accountState = addTestAccount(QString::fromNSString(movedDomainIdentifier));
        const auto account = accountState->account();
        account->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        OCC::AccountManager::instance()->saveAccount(account);
        const auto manager = installRegisteredDomain(QString::fromNSString(movedDomainIdentifier));
        manager.synchronousServiceReply = YES;
        serveExtension(manager, movedDomainIdentifier);

        restartFileProvider();
        OCC::Mac::FileProvider::instance()->configureXPC();
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        account->setUrl(QUrl(u"https://cloud.example.test/new-root"_s));
        OCC::AccountManager::instance()->saveAccount(account);
        return accountState;
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(configDirectory.isValid());
        QVERIFY(OCC::ConfigFile::setConfDir(configDirectory.path()));
        OCC::ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<OCC::SettingSource>>{};
        });
    }

    void cleanup()
    {
        for (const auto accountState : std::as_const(testAccounts)) {
            accountState->account()->setFileProviderDomainIdentifier({});
            OCC::AccountManager::instance()->removeAccountState(accountState);
        }
        testAccounts.clear();
        if (domainLookupMocksInstalled) {
            exchangeDomainLookupMocks();
            domainLookupMocksInstalled = false;
        }
        pendingDomainDiscovery = nil;
        discoveredDomains = nil;
        discoveredManagers = nil;
        domainDiscoveryError = nil;
        deferDomainDiscovery = false;
        suppressDomainDiscovery = false;
        domainManagerLookupCount = 0;
        domainAdditionError = nil;
        removeDomainError = nil;
        failingRemovalDomainIdentifier = nil;
        removedDomainIdentifiers = nil;
        pendingDomainAddition = nil;
        pendingDomainRemoval = nil;
        domainAdded = nil;
        addedDomainIdentifiers = nil;
        preservedDataUrl = nil;
        deferDomainAddition = false;
        deferDomainRemoval = false;
        domainRemovalCount = 0;
        lastRemovalMode = NSFileProviderDomainRemovalModeRemoveAll;
        revealedPaths.clear();
        // Deleting emits no finished signal, so a dialog left open by a failed test reveals nothing.
        while (const auto dialog = QApplication::activeModalWidget()) {
            delete dialog;
        }
    }

    void domainEnumerationDistinguishesEmptySuccessFromFailure_data()
    {
        QTest::addColumn<bool>("hasError");
        QTest::addColumn<bool>("deferReply");
        QTest::newRow("empty success") << false << false;
        QTest::newRow("error") << true << false;
        QTest::newRow("timeout") << false << true;
    }

    void domainEnumerationDistinguishesEmptySuccessFromFailure()
    {
        QFETCH(bool, hasError);
        QFETCH(bool, deferReply);
        installDomainLookupMocks();
        discoveredDomains = [[NSArray alloc] init];
        deferDomainDiscovery = deferReply;
        if (hasError) {
            domainDiscoveryError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        }
        @autoreleasepool {
            const auto owner = std::make_unique<OCC::Mac::FileProviderDomainManager>();
            auto succeeded = true;
            QElapsedTimer elapsed;
            elapsed.start();
            const auto domains = owner->getDomains(&succeeded);
            QVERIFY(elapsed.elapsed() < setupTimeoutUpperBoundMs);
            QVERIFY(domains.isEmpty());
            QCOMPARE(succeeded, !hasError && !deferReply);
        }
        if (deferReply) {
            pendingDomainDiscovery(@[], nil);
            QCOMPARE(domainManagerLookupCount, 0);
        }
    }

    void managerLookupUsesAcceptedDomainSnapshot_data()
    {
        QTest::addColumn<int>("replyMode");
        QTest::newRow("success") << 0;
        QTest::newRow("missing domain") << 1;
        QTest::newRow("error") << 2;
        QTest::newRow("timeout") << 3;
    }

    void managerLookupUsesAcceptedDomainSnapshot()
    {
        QFETCH(int, replyMode);
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        if (replyMode == 2) {
            domainDiscoveryError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        }
        deferDomainDiscovery = replyMode == 3;
        @autoreleasepool {
            QElapsedTimer elapsed;
            elapsed.start();
            const auto resolved =
                OCC::Mac::FileProviderUtils::managerForDomainIdentifier(replyMode == 1 ? u"missing-domain"_s : QString(u"registered-domain"_s));
            QVERIFY(elapsed.elapsed() < setupTimeoutUpperBoundMs);
            QVERIFY(resolved == (replyMode == 0 ? (NSFileProviderManager *)manager : nil));
        }
        if (replyMode == 3) {
            pendingDomainDiscovery(discoveredDomains, nil);
            QCOMPARE(domainManagerLookupCount, 0);
        }
    }

    void domainRequestsCompleteOrTimeOutSafely_data()
    {
        QTest::addColumn<QString>("operation");
        QTest::addColumn<int>("replyMode");
        for (const auto &operation : {u"disconnect"_s, u"reconnect"_s, u"signal"_s, u"root URL"_s}) {
            for (const auto &[mode, name] : {std::pair{0, "success"}, {1, "error"}, {2, "timeout"}, {3, "missing manager"}}) {
                const auto rowName = (operation + u' ' + QLatin1StringView(name)).toUtf8();
                QTest::newRow(rowName.constData()) << operation << mode;
            }
        }
    }

    void domainRequestsCompleteOrTimeOutSafely()
    {
        QFETCH(QString, operation);
        QFETCH(int, replyMode);
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        if (replyMode == 1) {
            manager.requestError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        }
        manager.deferRequestReply = replyMode == 2;
        if (replyMode == 3) {
            discoveredManagers = [[NSDictionary alloc] init];
        }
        @autoreleasepool {
            const auto owner = std::make_unique<OCC::Mac::FileProviderDomainManager>();
            QElapsedTimer elapsed;
            elapsed.start();
            if (operation == u"disconnect"_s) {
                QVERIFY(QMetaObject::invokeMethod(owner.get(),
                                                  "disconnectFileProviderDomainForAccount",
                                                  Qt::DirectConnection,
                                                  Q_ARG(const OCC::AccountState *, accountState),
                                                  Q_ARG(QString, u"Test disconnection"_s)));
            } else if (operation == u"reconnect"_s) {
                owner->reconnectAll();
            } else if (operation == u"signal"_s) {
                owner->signalEnumeratorChanged(accountState->account().data());
            } else {
                const auto path = owner->userVisibleUrlForDomainIdentifier(u"registered-domain"_s);
                QCOMPARE(path, replyMode == 0 ? u"/tmp/test-file-provider-item"_s : QString());
            }
            QVERIFY(elapsed.elapsed() < setupTimeoutUpperBoundMs);
            if (replyMode == 3) {
                QVERIFY(elapsed.elapsed() < backgroundThreadTimeoutMs);
            }
        }
        if (replyMode == 2) {
            if (operation == u"root URL"_s) {
                QVERIFY(manager.pendingVisibleUrlReply != nil);
                manager.pendingVisibleUrlReply(manager.visibleUrl, nil);
                manager.pendingVisibleUrlReply = nil;
            } else {
                QVERIFY(manager.pendingRequestReply != nil);
                manager.pendingRequestReply(nil);
                manager.pendingRequestReply = nil;
            }
        }
        const auto requested = replyMode == 3 ? 0 : 1;
        QCOMPARE(manager.disconnectCount, operation == u"disconnect"_s ? requested : 0);
        QCOMPARE(manager.reconnectCount, operation == u"reconnect"_s ? requested : 0);
        QCOMPARE(manager.visibleUrlCount, operation == u"root URL"_s ? requested : 0);
        const auto expectedSignals = operation == u"signal"_s ? requested : operation == u"reconnect"_s && replyMode == 0 ? 1 : 0;
        QCOMPARE(manager.signalCount, expectedSignals);
        if (manager.signalCount) {
            QVERIFY([manager.lastItemIdentifier isEqualToString:NSFileProviderWorkingSetContainerItemIdentifier]);
        }
        if (manager.disconnectCount) {
            QVERIFY([manager.lastDisconnectionReason isEqualToString:@"Test disconnection"]);
        }
    }

    void additionRequiresConfirmedDiscoveryAndReusesUnconfirmedIdentifier()
    {
        installDomainLookupMocks();
        const auto accountState = addTestAccount();
        addedDomainIdentifiers = [[NSMutableArray alloc] init];
        discoveredDomains = [[NSArray alloc] init];
        domainDiscoveryError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        auto owner = std::make_unique<OCC::Mac::FileProviderDomainManager>();

        QVERIFY(owner->addDomainForAccount(accountState).isEmpty());
        QCOMPARE(addedDomainIdentifiers.count, 0);
        QVERIFY(accountState->account()->fileProviderDomainIdentifier().isEmpty());
        domainDiscoveryError = nil;

        deferDomainAddition = true;
        QElapsedTimer elapsed;
        elapsed.start();
        QVERIFY(owner->addDomainForAccount(accountState).isEmpty());
        QVERIFY(elapsed.elapsed() < setupTimeoutUpperBoundMs);
        QCOMPARE(addedDomainIdentifiers.count, 1);
        QVERIFY(accountState->account()->fileProviderDomainIdentifier().isEmpty());
        QVERIFY(pendingDomainAddition != nil);

        domainAdditionError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        deferDomainAddition = false;
        QVERIFY(owner->addDomainForAccount(accountState).isEmpty());
        QCOMPARE(addedDomainIdentifiers.count, 2);
        QVERIFY([addedDomainIdentifiers[0] isEqualToString:addedDomainIdentifiers[1]]);
        QVERIFY(accountState->account()->fileProviderDomainIdentifier().isEmpty());
        domainAdditionError = nil;

        const auto confirmed = owner->addDomainForAccount(accountState);
        QCOMPARE(addedDomainIdentifiers.count, 3);
        QCOMPARE(confirmed, QString::fromNSString(addedDomainIdentifiers.firstObject));
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), confirmed);
        @autoreleasepool {
            owner.reset();
        }
        pendingDomainAddition(nil);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), confirmed);
    }

    void missingStoredDomainUsesFreshIdentifierUntilRegistrationIsConfirmed()
    {
        installDomainLookupMocks();
        const auto accountState = addTestAccount(u"stale-domain"_s);
        addedDomainIdentifiers = [[NSMutableArray alloc] init];
        discoveredDomains = [[NSArray alloc] init];
        domainAdditionError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const auto owner = std::make_unique<OCC::Mac::FileProviderDomainManager>();

        QVERIFY(owner->addDomainForAccount(accountState).isEmpty());
        QCOMPARE(addedDomainIdentifiers.count, 1);
        const auto pendingIdentifier = QString::fromNSString(addedDomainIdentifiers.firstObject);
        QVERIFY(!pendingIdentifier.isEmpty());
        QVERIFY(pendingIdentifier != u"stale-domain"_s);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), u"stale-domain"_s);

        QVERIFY(owner->addDomainForAccount(accountState).isEmpty());
        QCOMPARE(addedDomainIdentifiers.count, 2);
        QCOMPARE(QString::fromNSString(addedDomainIdentifiers.lastObject), pendingIdentifier);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), u"stale-domain"_s);
        domainAdditionError = nil;

        installRegisteredDomain(pendingIdentifier);
        QCOMPARE(owner->addDomainForAccount(accountState), pendingIdentifier);
        QCOMPARE(addedDomainIdentifiers.count, 2);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), pendingIdentifier);
    }

    void losingAuthenticationDisconnectsDomainThatExistedAtStart()
    {
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        restartFileProvider();
        const auto deleteFileProvider = qScopeGuard([] {
            delete OCC::Mac::FileProvider::instance();
        });

        accountState->handleInvalidCredentials();

        QTRY_COMPARE(manager.disconnectCount, 1);
        QTRY_VERIFY([manager.lastDisconnectionReason containsString:@"not authenticated"]);
    }

    void losingAuthenticationDisconnectsDomainOfAccountAddedAfterStart()
    {
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        restartFileProvider();
        const auto deleteFileProvider = qScopeGuard([] {
            delete OCC::Mac::FileProvider::instance();
        });
        const auto accountState = addTestAccount(u"registered-domain"_s);

        accountState->handleInvalidCredentials();

        QTRY_COMPARE(manager.disconnectCount, 1);
        QTRY_VERIFY([manager.lastDisconnectionReason containsString:@"not authenticated"]);
    }

    void losingAuthenticationDisconnectsOnceAfterDomainWasAddedRepeatedly()
    {
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        accountState->account()->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        const auto owner = restartFileProvider();
        const auto deleteFileProvider = qScopeGuard([] {
            delete OCC::Mac::FileProvider::instance();
        });
        QCOMPARE(owner->addDomainForAccount(accountState), u"registered-domain"_s);
        QCOMPARE(owner->addDomainForAccount(accountState), u"registered-domain"_s);

        accountState->handleInvalidCredentials();
        // The domain gets the requests in the order of the state changes, so every disconnect comes before this reconnect.
        Q_EMIT accountState->account()->pushNotificationsReady(accountState->account());

        QTRY_COMPARE(manager.signalCount, 1);
        QCOMPARE(manager.disconnectCount, 1);
        QVERIFY([manager.lastDisconnectionReason containsString:@"not authenticated"]);
    }

    void accountStateChangeReturnsBeforeFileProviderAnswers_data()
    {
        QTest::addColumn<bool>("connected");
        QTest::newRow("sign-in lost") << false;
        QTest::newRow("connected") << true;
    }

    void accountStateChangeReturnsBeforeFileProviderAnswers()
    {
        QFETCH(bool, connected);
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        accountState->account()->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        restartFileProvider();
        const auto deleteFileProvider = qScopeGuard([] {
            delete OCC::Mac::FileProvider::instance();
        });
        deferDomainDiscovery = true;

        if (connected) {
            Q_EMIT accountState->account()->pushNotificationsReady(accountState->account());
        } else {
            accountState->handleInvalidCredentials();
        }
        QTRY_VERIFY(pendingDomainDiscovery != nil);
        pendingDomainDiscovery(discoveredDomains, nil);

        // Signalling the working set is the last request of a reconnect.
        QTRY_COMPARE(connected ? manager.signalCount : manager.disconnectCount, 1);
        QCOMPARE(manager.reconnectCount, connected ? 1 : 0);
        QCOMPARE(manager.disconnectCount, connected ? 0 : 1);
    }

    void signInLossAndReconnectReachTheDomainInOrder()
    {
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        accountState->account()->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        restartFileProvider();
        const auto deleteFileProvider = qScopeGuard([] {
            delete OCC::Mac::FileProvider::instance();
        });
        deferDomainDiscovery = true;
        manager.deferRequestReply = YES;

        accountState->handleInvalidCredentials();
        Q_EMIT accountState->account()->pushNotificationsReady(accountState->account());

        QTRY_VERIFY(pendingDomainDiscovery != nil);
        // Take the held-back lookup, so a later one can be told apart from it.
        const auto lookup = pendingDomainDiscovery;
        pendingDomainDiscovery = nil;
        lookup(discoveredDomains, nil);
        QTRY_VERIFY(manager.pendingRequestReply != nil);
        QCOMPARE(manager.disconnectCount, 1);
        // The reconnect waits until fileproviderd answers the disconnect.
        QTest::qWait(prematureRequestWaitMs);
        QVERIFY(pendingDomainDiscovery == nil);
        QCOMPARE(manager.reconnectCount, 0);

        manager.deferRequestReply = NO;
        manager.pendingRequestReply(nil);
        QTRY_VERIFY(pendingDomainDiscovery != nil);
        pendingDomainDiscovery(discoveredDomains, nil);
        QTRY_COMPARE(manager.signalCount, 1);
        QCOMPARE(manager.reconnectCount, 1);
    }

    void quittingDisconnectsTheDomainAfterAWaitingReconnect_data()
    {
        QTest::addColumn<bool>("behindAnotherAccount");
        QTest::newRow("queued behind another account") << true;
        QTest::newRow("own lookup in flight") << false;
    }

    void quittingDisconnectsTheDomainAfterAWaitingReconnect()
    {
        QFETCH(bool, behindAnotherAccount);
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        accountState->account()->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        restartFileProvider();
        const auto deleteFileProvider = qScopeGuard([] {
            delete OCC::Mac::FileProvider::instance();
        });
        deferDomainDiscovery = true;

        if (behindAnotherAccount) {
            addTestAccount(u"other-domain"_s)->handleInvalidCredentials();
        }
        Q_EMIT accountState->account()->pushNotificationsReady(accountState->account());
        QTRY_VERIFY(pendingDomainDiscovery != nil);
        const auto lookup = pendingDomainDiscovery;
        pendingDomainDiscovery = nil;
        deferDomainDiscovery = false;
        const auto answered = std::make_shared<std::atomic_bool>(false);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, std::chrono::nanoseconds{replyDuringQuitDelay}.count()),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                       ^{
                           lookup(discoveredDomains, nil);
                           *answered = true;
                       });

        // Quitting removes every account, so keep the account states alive here instead of removing them in cleanup().
        const auto accountStates = OCC::AccountManager::instance()->accounts();
        testAccounts.clear();
        OCC::AccountManager::instance()->shutdown();
        // The client exits right after it quits, so the disconnect must have been sent when the quit returns.
        QCOMPARE(QString::fromNSString(manager.lastRequest), u"disconnectWithReason:options:completionHandler:"_s);

        QTRY_VERIFY(answered->load());
        QTest::qWait(prematureRequestWaitMs);
        QCOMPARE(QString::fromNSString(manager.lastRequest), u"disconnectWithReason:options:completionHandler:"_s);
        QVERIFY([manager.lastDisconnectionReason containsString:@"has been closed"]);
        QCOMPARE(manager.reconnectCount, behindAnotherAccount ? 0 : 1);
    }

    void removeAllDomainsReportsDiscoveryAndRemovalFailures()
    {
        installDomainLookupMocks();
        installRegisteredDomain();
        const auto owner = std::make_unique<OCC::Mac::FileProviderDomainManager>();
        domainDiscoveryError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        QVERIFY(!owner->removeAllDomains());
        QCOMPARE(domainRemovalCount, 0);
        domainDiscoveryError = nil;
        removeDomainError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        QVERIFY(!owner->removeAllDomains());
        QCOMPARE(domainRemovalCount, 1);
        removeDomainError = nil;
        QVERIFY(owner->removeAllDomains());
        QCOMPARE(domainRemovalCount, 2);
    }

    void wipeRequestsFullRemovalWhenPasswordDeletionIsUnconfirmed()
    {
        installDomainLookupMocks();
        const auto identifier = QUuid::createUuid().toString(QUuid::WithoutBraces);
        installRegisteredDomain(identifier);
        const auto accountState = addTestAccount(identifier);
        OCC::Mac::FileProviderDomainManager owner;

        QVERIFY(!owner.wipeDomainForAccount(accountState));
        QCOMPARE(domainRemovalCount, 1);
        QCOMPARE(lastRemovalMode.load(), NSFileProviderDomainRemovalModeRemoveAll);
    }

    void wipeCleansSupportDataWhenTheDomainIsAlreadyGone()
    {
        installDomainLookupMocks();
        discoveredDomains = @[];
        const auto parent = OCC::Mac::FileProviderUtils::fileProviderDomainsSupportDirectory();
        QVERIFY(parent.mkpath(u"."_s));
        QTemporaryDir support(parent.filePath(u"wipe-XXXXXX"_s));
        QVERIFY(support.isValid());
        const auto accountState = addTestAccount(QDir(support.path()).dirName());
        OCC::Mac::FileProviderDomainManager owner;

        QVERIFY(owner.wipeDomainForAccount(accountState));
        QVERIFY(!QDir(support.path()).exists());
    }

    void removingAccountWithoutDomainReturnsImmediately()
    {
        installDomainLookupMocks();
        suppressDomainDiscovery = true;
        const auto accountState = addTestAccount();
        OCC::Mac::FileProviderDomainManager owner;
        QElapsedTimer elapsed;
        elapsed.start();
        const auto result = owner.removeDomainByAccount(accountState);
        QVERIFY(elapsed.elapsed() < backgroundThreadTimeoutMs);
        QVERIFY(result.has_value());
        QVERIFY(result->isEmpty());
        QCOMPARE(domainRemovalCount, 0);
    }

    void replyCollectionWithNoRequestsDoesNotStartWork()
    {
        __block auto started = false;
        NSArray *results = nil;
        const auto succeeded = OCC::Mac::FileProviderUtils::waitForFileProviderReplies(
            0,
            "collecting no replies",
            ^(OCC::Mac::FileProviderUtils::RequestReplyHandler reply) {
                Q_UNUSED(reply)
                started = true;
            },
            &results);

        QVERIFY(succeeded);
        QVERIFY(!started);
        QVERIFY(results != nil);
        QCOMPARE(results.count, 0);
        QVERIFY(![results isKindOfClass:NSMutableArray.class]);
    }

    void replyCollectionPreservesOpaqueValuesAndAcceptsNilReplies_data()
    {
        QTest::addColumn<bool>("includeValues");
        QTest::newRow("nil replies") << false;
        QTest::newRow("opaque values") << true;
    }

    void replyCollectionPreservesOpaqueValuesAndAcceptsNilReplies()
    {
        QFETCH(bool, includeValues);
        NSArray *const nestedValue = @[ @"nested" ];
        __block auto acceptedCount = 0;
        __block auto acceptedExtra = YES;
        NSArray *results = nil;
        const auto succeeded = OCC::Mac::FileProviderUtils::waitForFileProviderReplies(
            3,
            "collecting successful replies",
            ^(OCC::Mac::FileProviderUtils::RequestReplyHandler reply) {
                acceptedCount += reply(includeValues ? @"first" : nil, nil);
                acceptedCount += reply(includeValues ? nestedValue : nil, nil);
                acceptedCount += reply(nil, nil);
                acceptedExtra = reply(@"extra", nil);
            },
            &results);

        QVERIFY(succeeded);
        QCOMPARE(acceptedCount, 3);
        QVERIFY(!acceptedExtra);
        QCOMPARE(results.count, includeValues ? 2 : 0);
        QVERIFY(![results isKindOfClass:NSMutableArray.class]);
        if (includeValues) {
            QVERIFY([results[0] isEqualToString:@"first"]);
            QVERIFY([results[1] isEqualToArray:nestedValue]);
        }
    }

    void replyCollectionPreservesSuccessfulValuesWhenAnotherReplyFails()
    {
        __block auto acceptedCount = 0;
        NSArray *results = nil;
        const auto succeeded = OCC::Mac::FileProviderUtils::waitForFileProviderReplies(
            3,
            "collecting replies including an error",
            ^(OCC::Mac::FileProviderUtils::RequestReplyHandler reply) {
                acceptedCount += reply(@"before", nil);
                acceptedCount += reply(@"error payload", [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil]);
                acceptedCount += reply(@"after", nil);
            },
            &results);

        QVERIFY(!succeeded);
        QCOMPARE(acceptedCount, 3);
        NSArray *const expected = @[ @"before", @"after" ];
        QVERIFY([results isEqualToArray:expected]);
        QVERIFY(![results isKindOfClass:NSMutableArray.class]);
    }

    void synchronousRequestRejectsDuplicateReplies()
    {
        id result = @"old value";
        __block auto acceptedFirst = NO;
        __block auto acceptedDuplicate = YES;
        const auto succeeded = OCC::Mac::FileProviderUtils::waitForFileProviderRequest(
            "testing duplicate replies",
            ^(OCC::Mac::FileProviderUtils::RequestReplyHandler reply) {
                acceptedFirst = reply(@"first", nil);
                acceptedDuplicate = reply(@"duplicate", [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil]);
            },
            &result);
        QVERIFY(succeeded);
        QVERIFY(acceptedFirst);
        QVERIFY(!acceptedDuplicate);
        QVERIFY([result isEqualToString:@"first"]);
    }

    void synchronousRequestAcceptsOnlyOneConcurrentReply()
    {
        const auto accepted = std::make_shared<std::atomic_int>(0);
        const auto rejected = std::make_shared<std::atomic_int>(0);
        const auto group = dispatch_group_create();
        id result = nil;
        const auto succeeded = OCC::Mac::FileProviderUtils::waitForFileProviderRequest(
            "testing concurrent replies",
            ^(OCC::Mac::FileProviderUtils::RequestReplyHandler reply) {
                for (NSString *const value in @[ @"first", @"second" ]) {
                    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                        if (reply(value, nil)) {
                            ++*accepted;
                        } else {
                            ++*rejected;
                        }
                    });
                }
            },
            &result);
        const auto completed = dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, setupTimeoutUpperBoundMs * NSEC_PER_MSEC));
        QVERIFY(succeeded);
        QCOMPARE(completed, 0);
        QCOMPARE(accepted->load(), 1);
        QCOMPARE(rejected->load(), 1);
        QVERIFY([result isEqualToString:@"first"] || [result isEqualToString:@"second"]);
    }

    void domainRemovalAttemptsPasswordDeletionFirst_data()
    {
        QTest::addColumn<bool>("confirmed");
        QTest::addColumn<bool>("suppressReply");
        QTest::newRow("confirmed password deletion") << true << false;
        QTest::newRow("failed password deletion") << false << false;
        QTest::newRow("password deletion timeout") << false << true;
    }

    void domainRemovalAttemptsPasswordDeletionFirst()
    {
        QFETCH(bool, confirmed);
        QFETCH(bool, suppressReply);
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto domain = discoveredDomains.firstObject;
        const auto remoteService = [TestClientCommunicationService new];
        remoteService.domainIdentifier = domain.identifier;
        remoteService.passwordDeletionReply = confirmed;
        remoteService.suppressPasswordDeletionReply = suppressReply;
        const auto connection = [TestXPCConnection new];
        connection.remoteService = remoteService;
        const auto service = [TestFileProviderService new];
        service.name = communicationServiceName;
        service.connection = (NSXPCConnection *)connection;
        manager.service = (NSFileProviderService *)service;
        preservedDataUrl = [NSURL fileURLWithPath:@"/tmp/password-deletion-preserved-data"];

        __block auto invalidationCount = 0;
        __block auto removalsBeforeInvalidation = -1;
        __block auto deletionRequestsBeforeRemoval = NSUInteger{0};
        __block auto deletionRepliedBeforeRemoval = false;
        connection.invalidationObserver = ^{
            ++invalidationCount;
            removalsBeforeInvalidation = domainRemovalCount;
            deletionRequestsBeforeRemoval = remoteService.passwordDeletionRequestCount;
            deletionRepliedBeforeRemoval = remoteService.passwordDeletionReplied;
        };

        OCC::Mac::FileProviderDomainManager owner;
        const auto result = owner.removeDomain(domain);
        connection.invalidationObserver = nil;

        QCOMPARE(invalidationCount, 1);
        QCOMPARE(removalsBeforeInvalidation, 0);
        QCOMPARE(deletionRequestsBeforeRemoval, NSUInteger{1});
        QCOMPARE(deletionRepliedBeforeRemoval, !suppressReply);
        QVERIFY(connection.invalidated);
        QCOMPARE(domainRemovalCount, 1);
        QVERIFY(result.has_value());
        QCOMPARE(*result, QString::fromNSString(preservedDataUrl.path));
    }

    void removalDistinguishesSuccessFromUnknownOutcome_data()
    {
        QTest::addColumn<int>("replyMode");
        QTest::newRow("no dirty data") << 0;
        QTest::newRow("preserved dirty data") << 1;
        QTest::newRow("error") << 2;
        QTest::newRow("timeout") << 3;
    }

    void removalDistinguishesSuccessFromUnknownOutcome()
    {
        QFETCH(int, replyMode);
        installDomainLookupMocks();
        installRegisteredDomain();
        if (replyMode == 1) {
            preservedDataUrl = [NSURL fileURLWithPath:@"/tmp/preserved-file-provider-data"];
        } else if (replyMode == 2) {
            removeDomainError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        }
        deferDomainRemoval = replyMode == 3;
        QStringList preservedPaths;
        @autoreleasepool {
            const auto owner = std::make_unique<OCC::Mac::FileProviderDomainManager>();
            QElapsedTimer elapsed;
            elapsed.start();
            const auto result = owner->removeDomainByIdentifier(u"registered-domain"_s, [&](QString path) {
                preservedPaths.append(path);
            });
            QVERIFY(elapsed.elapsed() < setupTimeoutUpperBoundMs);
            QCOMPARE(result, replyMode < 2);
        }
        QCOMPARE(domainRemovalCount, 1);
        if (replyMode == 3) {
            QVERIFY(preservedPaths.isEmpty());
            pendingDomainRemoval([NSURL fileURLWithPath:@"/tmp/late-preserved-file-provider-data"], nil);
            QCOMPARE(preservedPaths, QStringList{u"/tmp/late-preserved-file-provider-data"_s});
        } else if (replyMode == 1) {
            QCOMPARE(preservedPaths, QStringList{u"/tmp/preserved-file-provider-data"_s});
        } else {
            QVERIFY(preservedPaths.isEmpty());
        }
    }

    void itemVisiblePathCompletesOrTimesOutSafely_data()
    {
        QTest::addColumn<int>("replyMode");
        QTest::newRow("success") << 0;
        QTest::newRow("error") << 1;
        QTest::newRow("timeout") << 2;
        QTest::newRow("missing URL") << 3;
        QTest::newRow("missing manager") << 4;
    }

    void itemVisiblePathCompletesOrTimesOutSafely()
    {
        QFETCH(int, replyMode);
        installDomainLookupMocks();
        const auto manager = installRegisteredDomain();
        if (replyMode == 1) {
            manager.requestError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        }
        manager.deferRequestReply = replyMode == 2;
        if (replyMode == 3) {
            manager.visibleUrl = nil;
        } else if (replyMode == 4) {
            discoveredManagers = [[NSDictionary alloc] init];
        }
        @autoreleasepool {
            const auto item = [TestFileProviderItem new];
            item.itemIdentifier = @"test-item";
            item.parentItemIdentifier = NSFileProviderRootContainerItemIdentifier;
            item.filename = @"test-item.txt";
            item.documentSize = @1;
            QElapsedTimer elapsed;
            elapsed.start();
            const auto metadata = OCC::Mac::FileProviderItemMetadata::fromNSFileProviderItem((__bridge const void *)item, u"registered-domain"_s);
            QVERIFY(elapsed.elapsed() < setupTimeoutUpperBoundMs);
            QCOMPARE(metadata.userVisiblePath(), replyMode == 0 ? u"/tmp/test-file-provider-item"_s : u"Unknown"_s);
        }
        if (replyMode == 2) {
            QVERIFY(manager.pendingVisibleUrlReply != nil);
            manager.pendingVisibleUrlReply(manager.visibleUrl, nil);
            manager.pendingVisibleUrlReply = nil;
        }
        if (replyMode != 4) {
            QVERIFY([manager.lastItemIdentifier isEqualToString:@"test-item"]);
        }
    }

    void settingsMigrationFailureKeepsLegacyMappingsAndXpcAvailable()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        installDomainLookupMocks();
        OCC::ConfigFile config;
        config.setFileProviderDomainsAppSandboxMigrationCompleted(false);
        config.setMacFileProviderModeEnabled(false);
        QSettings legacySettings(config.configFile(), QSettings::IniFormat);
        legacySettings.setValue(u"FileProviderDomainUuids/legacy-account"_s, u"legacy-domain"_s);
        legacySettings.sync();
        const auto oldLegacyAccounts = [NSUserDefaults.standardUserDefaults objectForKey:@"enabledAccounts"];
        const auto restorePreferences = qScopeGuard([oldLegacyAccounts] {
            if (oldLegacyAccounts != nil) {
                [NSUserDefaults.standardUserDefaults setObject:oldLegacyAccounts forKey:@"enabledAccounts"];
            } else {
                [NSUserDefaults.standardUserDefaults removeObjectForKey:@"enabledAccounts"];
            }
            OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        });
        [NSUserDefaults.standardUserDefaults setObject:@[ @"legacy-account" ] forKey:@"enabledAccounts"];
        domainDiscoveryError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];

        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        QVERIFY(OCC::Mac::FileProvider::instance()->xpc() != nullptr);
        controller->performStartupReconciliation();
        QVERIFY(!config.fileProviderDomainsAppSandboxMigrationCompleted());
        legacySettings.sync();
        QCOMPARE(legacySettings.value(u"FileProviderDomainUuids/legacy-account"_s).toString(), u"legacy-domain"_s);
        QVERIFY([[NSUserDefaults.standardUserDefaults objectForKey:@"enabledAccounts"] isEqualToArray:@[ @"legacy-account" ]]);
        QCOMPARE(domainRemovalCount, 0);
    }

    void settingsDisableRetainsDomainAfterUnconfirmedRemoval_data()
    {
        QTest::addColumn<bool>("cleanDataKnown");
        QTest::addColumn<bool>("lateReply");
        QTest::newRow("unknown dirty data, native error") << false << false;
        QTest::newRow("clean data, native error") << true << false;
        QTest::newRow("unknown dirty data, late removal") << false << true;
        QTest::newRow("clean data, late removal") << true << true;
    }

    void settingsDisableRetainsDomainAfterUnconfirmedRemoval()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        QFETCH(bool, cleanDataKnown);
        QFETCH(bool, lateReply);
        installDomainLookupMocks();
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto accountState = addTestAccount(u"registered-domain"_s);
        const auto account = accountState->account();
        const auto manager = installRegisteredDomain();
        if (cleanDataKnown) {
            const auto remoteService = [[TestClientCommunicationService alloc] init];
            remoteService.domainIdentifier = @"registered-domain";
            const auto connection = [[TestXPCConnection alloc] init];
            connection.remoteService = remoteService;
            const auto service = [[TestFileProviderService alloc] init];
            service.name = communicationServiceName;
            service.connection = (NSXPCConnection *)connection;
            manager.service = (NSFileProviderService *)service;
        }
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        OCC::Mac::FileProvider::instance()->configureXPC();
        const auto dirtyData = OCC::Mac::FileProvider::instance()->fileProviderDomainHasDirtyUserData(u"registered-domain"_s);
        QCOMPARE(dirtyData.has_value(), cleanDataKnown);
        if (dirtyData) {
            QVERIFY(!*dirtyData);
        }
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        if (lateReply) {
            deferDomainRemoval = true;
        } else {
            removeDomainError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        }
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);
        const QSignalSpy completed(controller, &OCC::Mac::FileProviderSettingsController::fileProviderModeApplyFinished);
        controller->setFileProviderModeEnabled(false);
        QTRY_VERIFY_WITH_TIMEOUT(!controller->isOperationInProgress(), setupTimeoutUpperBoundMs);
        QCOMPARE(account->fileProviderDomainIdentifier(), u"registered-domain"_s);
        QCOMPARE(changed.count(), 0);
        QCOMPARE(completed.count(), 1);
        QCOMPARE(completed.first().at(1).toStringList(), QStringList{account->userIdAtHostWithPort()});
        if (lateReply) {
            QVERIFY(pendingDomainRemoval != nil);
            pendingDomainRemoval(nil, nil);
            QCoreApplication::processEvents();
            QCOMPARE(account->fileProviderDomainIdentifier(), u"registered-domain"_s);
            QCOMPARE(changed.count(), 0);
        }
    }

    void settingsResetDoesNotRecreateDomainAfterFailedRemoval()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        installDomainLookupMocks();
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto accountState = addTestAccount(u"registered-domain"_s);
        installRegisteredDomain();
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        OCC::Mac::FileProvider::instance()->configureXPC();
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        addedDomainIdentifiers = [[NSMutableArray alloc] init];
        removeDomainError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);

        controller->resetVfsForAccount(accountState->account()->fileProviderDomainIdentifier());
        QTRY_VERIFY_WITH_TIMEOUT(!controller->isOperationInProgress(), setupTimeoutUpperBoundMs);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), u"registered-domain"_s);
        QCOMPARE(addedDomainIdentifiers.count, 0);
        QCOMPARE(changed.count(), 0);
        OCC::ConfigFile().setMacFileProviderModeEnabled(false);
    }

    void settingsResetFinishesWhilePreservedDataDialogIsOpen()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        installDomainLookupMocks();
        const auto exchangeFileViewer = [] {
            method_exchangeImplementations(class_getInstanceMethod(NSWorkspace.class, @selector(activateFileViewerSelectingURLs:)),
                                           class_getInstanceMethod(TestWorkspace.class, @selector(activateFileViewerSelectingURLs:)));
        };
        exchangeFileViewer();
        const auto restoreFileViewer = qScopeGuard(exchangeFileViewer);
        // A modal loop in a main-queue block would block this test, Qt's timers included; a run loop timer can still end it.
        const auto abortModalLoop = [NSTimer timerWithTimeInterval:setupTimeoutUpperBoundMs / 1000.0 repeats:YES block:^(NSTimer *) { [NSApp abortModal]; }];
        [NSRunLoop.mainRunLoop addTimer:abortModalLoop forMode:NSRunLoopCommonModes];
        const auto stopAbortingModalLoops = qScopeGuard([abortModalLoop] {
            [abortModalLoop invalidate];
        });
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto domainIdentifier = u"registered-domain"_s;
        const auto account = addTestAccount(domainIdentifier)->account();
        installRegisteredDomain(domainIdentifier);
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        preservedDataUrl = [NSURL fileURLWithPath:@"/tmp/preserved-file-provider-data"];
        addedDomainIdentifiers = NSMutableArray.array;
        deferDomainAddition = true;

        controller->resetVfsForAccount(domainIdentifier);
        QTRY_VERIFY_WITH_TIMEOUT(pendingDomainAddition != nil, setupTimeoutUpperBoundMs);
        const auto replacement = addedDomainIdentifiers.firstObject;
        const auto manager = installRegisteredDomain(QString::fromNSString(replacement));
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager, replacement);
        pendingDomainAddition(nil);

        QTRY_VERIFY_WITH_TIMEOUT(!controller->isOperationInProgress(), setupTimeoutUpperBoundMs);
        const QPointer dialog = qobject_cast<QMessageBox *>(QApplication::activeModalWidget());
        QVERIFY(dialog);
        QCOMPARE(account->fileProviderDomainIdentifier(), QString::fromNSString(replacement));
        QCOMPARE(extension.configurationRequestCount, NSUInteger{1});
        QVERIFY(revealedPaths.isEmpty());

        dialog->button(QMessageBox::Ok)->click();
        QCOMPARE(revealedPaths, QStringList{QString::fromNSString(preservedDataUrl.path)});
        QTRY_VERIFY(!dialog);
    }

    void changedBindingKeepsOriginalDomainAfterFailedRemoval()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        installDomainLookupMocks();
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto domainIdentifier = u"registered-domain"_s;
        const auto accountState = addTestAccount(domainIdentifier);
        const auto account = accountState->account();
        account->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        OCC::AccountManager::instance()->saveAccount(account);
        const auto manager = installRegisteredDomain(domainIdentifier);
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager);

        restartFileProvider();
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        OCC::Mac::FileProvider::instance()->configureXPC();
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto configurationCount = extension.configurationRequestCount;
        QVERIFY(configurationCount > 0);
        const auto reconnectCount = manager.reconnectCount;
        addedDomainIdentifiers = NSMutableArray.array;
        removeDomainError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const QSignalSpy operation(controller, &OCC::Mac::FileProviderSettingsController::operationInProgressChanged);
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);

        account->setUrl(QUrl(u"https://cloud.example.test/new-root"_s));
        OCC::AccountManager::instance()->saveAccount(account);
        OCC::Mac::FileProvider::instance()->configureXPC();
        QCOMPARE(extension.configurationRequestCount, configurationCount);
        QCoreApplication::processEvents();
        QCOMPARE(operation.size(), 0);

        QVERIFY(QMetaObject::invokeMethod(accountState, "slotPushNotificationsReady"));
        const auto owner = OCC::Mac::FileProvider::instance()->xpc();
        QVERIFY(QMetaObject::invokeMethod(owner, "checkFileProviderDomains"));
        QCoreApplication::processEvents();
        QCOMPARE(operation.size(), 0);
        QCOMPARE(extension.configurationRequestCount, configurationCount);

        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(operation.size(), 2, setupTimeoutUpperBoundMs);
        QCOMPARE(extension.configurationRequestCount, configurationCount);
        QCOMPARE(manager.reconnectCount, reconnectCount);
        QCOMPARE(lastRemovalMode.load(), NSFileProviderDomainRemovalModePreserveDirtyUserData);
        QCOMPARE(account->fileProviderDomainIdentifier(), domainIdentifier);
        QCOMPARE(addedDomainIdentifiers.count, 0);
        QCOMPARE(changed.size(), 0);

        removeDomainError = nil;
        deferDomainRemoval = true;
        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_VERIFY_WITH_TIMEOUT(pendingDomainRemoval != nil, setupTimeoutUpperBoundMs);
        account->setUrl(QUrl(u"https://cloud.example.test/later-root"_s));
        OCC::AccountManager::instance()->saveAccount(account);
        pendingDomainRemoval(nil, nil);
        pendingDomainRemoval = nil;
        deferDomainRemoval = false;

        QTRY_COMPARE_WITH_TIMEOUT(operation.size(), 4, setupTimeoutUpperBoundMs);
        QCOMPARE(account->fileProviderDomainIdentifier(), domainIdentifier);
        QCOMPARE(addedDomainIdentifiers.count, 0);
        QCOMPARE(changed.size(), 0);

        discoveredDomains = @[];
        discoveredManagers = @{};
        domainAdditionError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(operation.size(), 6, setupTimeoutUpperBoundMs);
        QCOMPARE(account->fileProviderDomainIdentifier(), domainIdentifier);
        QCOMPARE(changed.size(), 0);
        QCOMPARE(addedDomainIdentifiers.count, 1);

        domainAdditionError = nil;
        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, setupTimeoutUpperBoundMs);
        QCOMPARE(addedDomainIdentifiers.count, 2);
        QCOMPARE(account->fileProviderDomainIdentifier(), QString::fromNSString(addedDomainIdentifiers.firstObject));
        QCOMPARE(account->fileProviderDomainIdentifier(), QString::fromNSString(addedDomainIdentifiers.lastObject));
    }

    void aFailedResetCompletesWithoutAnotherConnectionCheck_data()
    {
        QTest::addColumn<bool>("removalFails");
        QTest::newRow("removal fails once") << true;
        QTest::newRow("registration fails once") << false;
    }

    void aFailedResetCompletesWithoutAnotherConnectionCheck()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        QFETCH(bool, removalFails);
        const auto accountState = addAccountWithMovedDavRoot();
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        const auto manager = (TestFileProviderManager *)discoveredManagers[movedDomainIdentifier];
        __block TestClientCommunicationService *addedDomainExtension = nil;
        domainAdded = ^(NSString *identifier) { addedDomainExtension = serveExtension(manager, identifier); };
        auto &failure = removalFails ? removeDomainError : domainAdditionError;
        failure = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const QSignalSpy operation(controller, &OCC::Mac::FileProviderSettingsController::operationInProgressChanged);
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);

        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(operation.size(), 2, setupTimeoutUpperBoundMs);
        QCOMPARE(changed.size(), 0);
        failure = nil;

        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, setupTimeoutUpperBoundMs);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), QString::fromNSString(addedDomainExtension.domainIdentifier));
        QCOMPARE(QString::fromNSString(addedDomainExtension.serverUrl), u"https://cloud.example.test/new-root"_s);
    }

    void aFailingResetStopsRetryingAfterTheLastRetry()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        const auto accountState = addAccountWithMovedDavRoot();
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        removeDomainError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const QSignalSpy operation(controller, &OCC::Mac::FileProviderSettingsController::operationInProgressChanged);
        // Every attempt starts and finishes an operation.
        const auto operationChanges = 2 * (1 + resetRetries);

        Q_EMIT accountState->fileProviderBindingValidated();
        // QTRY_COMPARE would wait three times as long on failure, beyond QtTest's 5-minute limit for a test function.
        QVERIFY(QTest::qWaitFor(
            [&operation] {
                return operation.size() >= operationChanges;
            },
            resetRetryDelaysMs + setupTimeoutUpperBoundMs));
        QTest::qWait(longestResetRetryDelayMs + firstResetRetryDelayMs);
        QCOMPARE(operation.size(), operationChanges);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), QString::fromNSString(movedDomainIdentifier));
    }

    void aResetFailingWhileARetryIsPendingSchedulesNoOtherRetry()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        const auto accountState = addAccountWithMovedDavRoot();
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        removeDomainError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const QSignalSpy operation(controller, &OCC::Mac::FileProviderSettingsController::operationInProgressChanged);
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);

        Q_EMIT accountState->fileProviderBindingValidated();
        Q_EMIT accountState->fileProviderBindingValidated();
        // Both resets and the first retry failed.
        QTRY_COMPARE_WITH_TIMEOUT(operation.size(), 6, setupTimeoutUpperBoundMs);
        // The second retry is due 2 seconds after the first one.
        QTest::qWait(firstResetRetryDelayMs);
        QCOMPARE(operation.size(), 6);

        removeDomainError = nil;
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, setupTimeoutUpperBoundMs);
        QCOMPARE(operation.size(), 8);
    }

    void aPendingRetryDoesNothingAfterAnotherResetSucceeded()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        const auto accountState = addAccountWithMovedDavRoot();
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        addedDomainIdentifiers = NSMutableArray.array;
        removeDomainError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        const QSignalSpy operation(controller, &OCC::Mac::FileProviderSettingsController::operationInProgressChanged);
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);

        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(operation.size(), 4, setupTimeoutUpperBoundMs);
        removeDomainError = nil;
        Q_EMIT accountState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, setupTimeoutUpperBoundMs);
        const auto replacement = accountState->account()->fileProviderDomainIdentifier();

        // The retry still pending from the second failed attempt is due after 2 seconds.
        QTest::qWait(3 * firstResetRetryDelayMs);
        QCOMPARE(operation.size(), 6);
        QCOMPARE(addedDomainIdentifiers.count, 1);
        QCOMPARE(accountState->account()->fileProviderDomainIdentifier(), replacement);
    }

    void fileProviderAccountUpdate_data()
    {
        QTest::addColumn<QUrl>("serverUrl");
        QTest::addColumn<QString>("userId");
        QTest::addColumn<QString>("password");
        QTest::addColumn<bool>("needsReset");
        QTest::newRow("WebDAV path") << QUrl(u"https://cloud.example.test/new-root"_s) << u"alice"_s << u"password"_s << true;
        QTest::newRow("host") << QUrl(u"https://moved.example.test"_s) << u"alice"_s << u"password"_s << true;
        QTest::newRow("different port") << QUrl(u"https://cloud.example.test:8443"_s) << u"alice"_s << u"password"_s << true;
        QTest::newRow("trailing slash") << QUrl(u"https://cloud.example.test/"_s) << u"alice"_s << u"password"_s << false;
        QTest::newRow("default port") << QUrl(u"https://cloud.example.test:443"_s) << u"alice"_s << u"password"_s << false;
        QTest::newRow("backend user") << QUrl(u"https://cloud.example.test"_s) << u"new-backend-id"_s << u"password"_s << true;
        QTest::newRow("renewed password") << QUrl(u"https://cloud.example.test"_s) << u"alice"_s << u"renewed-password"_s << false;
        QTest::newRow("same settings") << QUrl(u"https://cloud.example.test"_s) << u"alice"_s << u"password"_s << false;
    }

    void fileProviderAccountUpdate()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        QFETCH(QUrl, serverUrl);
        QFETCH(QString, userId);
        QFETCH(QString, password);
        QFETCH(bool, needsReset);
        installDomainLookupMocks();
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto domainIdentifier = u"registered-domain"_s;
        const auto accountState = addTestAccount(domainIdentifier);
        const auto account = accountState->account();
        account->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
        OCC::AccountManager::instance()->saveAccount(account);
        const auto manager = installRegisteredDomain(domainIdentifier);
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager);
        extension.passwordDeletionReply = YES;

        restartFileProvider();
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        OCC::Mac::FileProvider::instance()->configureXPC();
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        QVERIFY(QMetaObject::invokeMethod(accountState, "slotPushNotificationsReady"));
        const auto owner = OCC::Mac::FileProvider::instance()->xpc();
        const auto configurationCount = extension.configurationRequestCount;
        QVERIFY(configurationCount > 0);
        const auto previouslySentUrl = QString::fromNSString(extension.serverUrl);
        addedDomainIdentifiers = NSMutableArray.array;
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);

        account->setUrl(serverUrl);
        account->setDavUser(userId);
        account->setCredentials(new FileProviderTestCredentials(u"alice"_s, password));
        OCC::AccountManager::instance()->saveAccount(account);
        Q_EMIT accountState->fileProviderBindingValidated();
        if (needsReset) {
            QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, setupTimeoutUpperBoundMs);
            QCOMPARE(domainRemovalCount, 1);
            QCOMPARE(lastRemovalMode.load(), NSFileProviderDomainRemovalModePreserveDirtyUserData);
            QCOMPARE(addedDomainIdentifiers.count, 1);
            QCOMPARE(account->fileProviderDomainIdentifier(), QString::fromNSString(addedDomainIdentifiers.firstObject));
            QVERIFY(account->fileProviderDomainIdentifier() != domainIdentifier);
            QCOMPARE(extension.configurationRequestCount, configurationCount);
            Q_EMIT accountState->fileProviderBindingValidated();
            QVERIFY(!controller->isOperationInProgress());
        } else {
            owner->authenticateFileProviderDomain(domainIdentifier);
            QCoreApplication::processEvents();
            QCOMPARE(extension.configurationRequestCount, configurationCount + 1);
            QCOMPARE(QString::fromNSString(extension.userId), userId);
            QCOMPARE(QString::fromNSString(extension.password), password);
            QCOMPARE(QString::fromNSString(extension.serverUrl), previouslySentUrl);
            QCOMPARE(domainRemovalCount, 0);
            QCOMPARE(addedDomainIdentifiers.count, 0);
            QCOMPARE(account->fileProviderDomainIdentifier(), domainIdentifier);
        }
    }

    void aResetTargetsItsOwnDomainAndDoesNotBlockLaterAccounts_data()
    {
        QTest::addColumn<bool>("firstRemovalFails");
        QTest::addColumn<bool>("restartAfterFailedAdd");
        QTest::newRow("first removal fails") << true << false;
        QTest::newRow("second account moves to the first account host") << false << false;
        QTest::newRow("restart after failed replacement") << false << true;
    }

    void aResetTargetsItsOwnDomainAndDoesNotBlockLaterAccounts()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }
        QFETCH(bool, firstRemovalFails);
        QFETCH(bool, restartAfterFailedAdd);
        installDomainLookupMocks();
        OCC::ConfigFile().setFileProviderDomainsAppSandboxMigrationCompleted(true);
        const auto accountManager = OCC::AccountManager::instance();
        const auto firstId = u"first-domain"_s;
        const auto secondId = u"second-domain"_s;
        const auto firstState = addTestAccount(firstId, QUrl(u"https://cloud.example.test/first"_s));
        const auto secondState = addTestAccount(secondId, QUrl(u"https://other.example.test/second"_s));
        for (const auto state : {firstState, secondState}) {
            const auto account = state->account();
            account->setCredentials(new FileProviderTestCredentials(u"alice"_s, u"password"_s));
            accountManager->saveAccount(account);
        }

        const auto firstManager = installRegisteredDomain(firstId);
        const auto firstDomain = discoveredDomains.firstObject;
        const auto secondManager = installRegisteredDomain(secondId);
        const auto secondDomain = discoveredDomains.firstObject;
        discoveredDomains = @[ firstDomain, secondDomain ];
        discoveredManagers = @{
            firstDomain.identifier : (NSFileProviderManager *)firstManager,
            secondDomain.identifier : (NSFileProviderManager *)secondManager,
        };
        firstManager.synchronousServiceReply = YES;
        secondManager.synchronousServiceReply = YES;
        const auto firstExtension = serveExtension(firstManager, firstDomain.identifier);
        const auto secondExtension = serveExtension(secondManager, secondDomain.identifier);
        firstExtension.passwordDeletionReply = YES;
        secondExtension.passwordDeletionReply = YES;

        restartFileProvider();
        const auto controller = OCC::Mac::FileProviderSettingsController::instance();
        OCC::Mac::FileProvider::instance()->configureXPC();
        OCC::ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            OCC::ConfigFile().setMacFileProviderModeEnabled(false);
        });
        QVERIFY(QMetaObject::invokeMethod(firstState, "slotPushNotificationsReady"));
        QVERIFY(QMetaObject::invokeMethod(secondState, "slotPushNotificationsReady"));
        const auto secondConfigurationCount = secondExtension.configurationRequestCount;

        if (firstRemovalFails) {
            firstState->account()->setUrl(QUrl(u"https://cloud.example.test/moved-first"_s));
            accountManager->saveAccount(firstState->account());
            failingRemovalDomainIdentifier = firstDomain.identifier;
            removeDomainError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
        }
        secondState->account()->setUrl(QUrl(u"https://cloud.example.test/moved-second"_s));
        accountManager->saveAccount(secondState->account());
        QCOMPARE(accountManager->accountFromUserId(secondState->account()->userIdAtHostWithPort()).data(), firstState);

        addedDomainIdentifiers = NSMutableArray.array;
        removedDomainIdentifiers = NSMutableArray.array;
        const QSignalSpy changed(controller, &OCC::Mac::FileProviderSettingsController::vfsEnabledForAccountChanged);
        if (firstRemovalFails) {
            Q_EMIT firstState->fileProviderBindingValidated();
        }
        if (restartAfterFailedAdd) {
            domainAdditionError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
            Q_EMIT secondState->fileProviderBindingValidated();
            QTRY_VERIFY_WITH_TIMEOUT(!controller->isOperationInProgress(), setupTimeoutUpperBoundMs);
            QCOMPARE(addedDomainIdentifiers.count, 1);
            QCOMPARE(changed.size(), 0);

            domainAdditionError = nil;
            discoveredDomains = @[ firstDomain ];
            discoveredManagers = @{firstDomain.identifier : (NSFileProviderManager *)firstManager};
            restartFileProvider();
            controller->performStartupReconciliation();
            QCOMPARE(firstState->account()->fileProviderDomainIdentifier(), firstId);
            QCOMPARE(secondState->account()->fileProviderDomainIdentifier(), secondId);
            QCOMPARE(addedDomainIdentifiers.count, 1);
        }
        Q_EMIT secondState->fileProviderBindingValidated();
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, setupTimeoutUpperBoundMs);
        QCOMPARE(removedDomainIdentifiers.count, firstRemovalFails ? 2 : 1);
        if (firstRemovalFails) {
            QCOMPARE(QString::fromNSString(removedDomainIdentifiers.firstObject), firstId);
        }
        QCOMPARE(QString::fromNSString(removedDomainIdentifiers.lastObject), secondId);
        QCOMPARE(firstState->account()->fileProviderDomainIdentifier(), firstId);
        QCOMPARE(addedDomainIdentifiers.count, restartAfterFailedAdd ? 2 : 1);
        const auto freshIdentifier = QString::fromNSString(addedDomainIdentifiers.lastObject);
        QCOMPARE(secondState->account()->fileProviderDomainIdentifier(), freshIdentifier);
        QCOMPARE(secondExtension.configurationRequestCount, secondConfigurationCount);
        const auto settings = OCC::ConfigFile::settingsWithGroup(u"Accounts"_s);
        settings->beginGroup(secondState->account()->id());
        QCOMPARE(settings->value(u"fileProviderDomainIdentifier"_s).toString(), freshIdentifier);
    }

    void domainDiscoveryCollectsAvailableManagers()
    {
        installDomainLookupMocks();
        const auto availableDomain = [[NSFileProviderDomain alloc] initWithIdentifier:@"available-domain" displayName:@"Available domain"];
        const auto unavailableDomain = [[NSFileProviderDomain alloc] initWithIdentifier:@"unavailable-domain" displayName:@"Unavailable domain"];
        const auto manager = [TestFileProviderManager new];
        discoveredDomains = [[NSArray alloc] initWithObjects:availableDomain, unavailableDomain, nil];
        discoveredManagers = [[NSDictionary alloc] initWithObjectsAndKeys:(NSFileProviderManager *)manager, availableDomain.identifier, nil];

        const auto managers = OCC::Mac::FileProviderXPCUtils::getDomainManagers();
        QCOMPARE(managers.count, 1);
        QVERIFY(managers.firstObject == (NSFileProviderManager *)manager);
    }

    void domainDiscoveryErrorAndEmptyResult_data()
    {
        QTest::addColumn<bool>("hasError");
        QTest::newRow("empty domains") << false;
        QTest::newRow("discovery error") << true;
    }

    void domainDiscoveryErrorAndEmptyResult()
    {
        QFETCH(bool, hasError);
        installDomainLookupMocks();
        discoveredDomains = [[NSArray alloc] init];
        if (hasError) {
            domainDiscoveryError = [[NSError alloc] initWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        }

        const auto managers = OCC::Mac::FileProviderXPCUtils::getDomainManagers();
        QCOMPARE(managers.count, 0);
    }

    void domainDiscoveryTimesOutAndIgnoresLateReply_data()
    {
        QTest::addColumn<bool>("discardReply");
        QTest::newRow("discarded reply") << true;
        QTest::newRow("late reply") << false;
    }

    void domainDiscoveryTimesOutAndIgnoresLateReply()
    {
        QFETCH(bool, discardReply);
        installDomainLookupMocks();
        deferDomainDiscovery = true;
        suppressDomainDiscovery = discardReply;

        @autoreleasepool {
            QElapsedTimer elapsed;
            elapsed.start();
            const auto managers = OCC::Mac::FileProviderXPCUtils::getDomainManagers();
            QVERIFY2(elapsed.elapsed() < setupTimeoutUpperBoundMs, "Domain discovery did not return within the setup timeout bound.");
            QCOMPARE(managers.count, 0);
        }

        if (discardReply) {
            QVERIFY(pendingDomainDiscovery == nil);
            return;
        }

        QVERIFY(pendingDomainDiscovery != nil);
        const auto domain = [[NSFileProviderDomain alloc] initWithIdentifier:@"late-domain" displayName:@"Late domain"];
        const auto manager = [TestFileProviderManager new];
        discoveredManagers = [[NSDictionary alloc] initWithObjectsAndKeys:(NSFileProviderManager *)manager, domain.identifier, nil];
        pendingDomainDiscovery(@[ domain ], nil);
        QCOMPARE(domainManagerLookupCount, 0);
        pendingDomainDiscovery = nil;
    }

    void serviceLookupTimesOutWithStablePartialResults_data()
    {
        QTest::addColumn<bool>("includeImmediateReply");
        QTest::addColumn<bool>("discardReplies");
        QTest::newRow("discarded replies") << false << true;
        QTest::newRow("late replies") << false << false;
        QTest::newRow("partial replies") << true << false;
    }

    void serviceLookupTimesOutWithStablePartialResults()
    {
        QFETCH(bool, includeImmediateReply);
        QFETCH(bool, discardReplies);
        const auto service = [TestFileProviderService new];
        service.name = communicationServiceName;
        const auto immediateManager = [TestFileProviderManager new];
        immediateManager.service = (NSFileProviderService *)service;
        const auto lateManager = [TestFileProviderManager new];
        lateManager.service = (NSFileProviderService *)service;
        lateManager.deferServiceReply = YES;
        lateManager.suppressServiceReply = discardReplies;
        const auto laterManager = [TestFileProviderManager new];
        laterManager.service = (NSFileProviderService *)service;
        laterManager.deferServiceReply = YES;
        laterManager.suppressServiceReply = discardReplies;

        __weak NSArray *weakServices = nil;
        @autoreleasepool {
            const auto managers = [NSMutableArray arrayWithObjects:(NSFileProviderManager *)lateManager, (NSFileProviderManager *)laterManager, nil];
            if (includeImmediateReply) {
                [managers addObject:(NSFileProviderManager *)immediateManager];
            }

            QElapsedTimer elapsed;
            elapsed.start();
            auto services = OCC::Mac::FileProviderXPCUtils::getFileProviderServices(managers);
            weakServices = services;
            QVERIFY2(elapsed.elapsed() < setupTimeoutUpperBoundMs, "Service lookup did not return within the setup timeout bound.");
            QVERIFY(services != nil);
            QCOMPARE(services.count, includeImmediateReply ? 1 : 0);
            if (!discardReplies) {
                [lateManager replyToServiceRequest];
            }
            QCOMPARE(services.count, includeImmediateReply ? 1 : 0);
            if (includeImmediateReply) {
                QVERIFY(services.firstObject[communicationServiceName] == (NSFileProviderService *)service);
            }
            services = nil;
        }
        if (includeImmediateReply) {
            QVERIFY(weakServices == nil);
        }

        if (!discardReplies) {
            [laterManager replyToServiceRequest];
        }
    }

    void connectionLookupTimesOutAndInvalidatesLateConnections_data()
    {
        QTest::addColumn<bool>("includeImmediateReply");
        QTest::addColumn<bool>("discardReplies");
        QTest::newRow("discarded replies") << false << true;
        QTest::newRow("late replies") << false << false;
        QTest::newRow("partial replies") << true << false;
    }

    void connectionLookupTimesOutAndInvalidatesLateConnections()
    {
        QFETCH(bool, includeImmediateReply);
        QFETCH(bool, discardReplies);
        const auto immediateConnection = [TestXPCConnection new];
        const auto lateConnection = [TestXPCConnection new];
        const auto laterConnection = [TestXPCConnection new];
        const auto immediateService = [TestFileProviderService new];
        immediateService.connection = (NSXPCConnection *)immediateConnection;
        const auto lateService = [TestFileProviderService new];
        lateService.connection = (NSXPCConnection *)lateConnection;
        lateService.deferConnectionReply = YES;
        lateService.suppressConnectionReply = discardReplies;
        const auto laterService = [TestFileProviderService new];
        laterService.connection = (NSXPCConnection *)laterConnection;
        laterService.deferConnectionReply = YES;
        laterService.suppressConnectionReply = discardReplies;

        __weak NSArray *weakConnections = nil;
        @autoreleasepool {
            const auto services = [NSMutableArray arrayWithObjects:@{communicationServiceName : (NSFileProviderService *)lateService},
                                                                   @{communicationServiceName : (NSFileProviderService *)laterService},
                                                                   nil];
            if (includeImmediateReply) {
                [services addObject:@{communicationServiceName : (NSFileProviderService *)immediateService}];
            }

            QElapsedTimer elapsed;
            elapsed.start();
            auto connections = OCC::Mac::FileProviderXPCUtils::connectToFileProviderServices(services);
            weakConnections = connections;
            QVERIFY2(elapsed.elapsed() < setupTimeoutUpperBoundMs, "Connection lookup did not return within the setup timeout bound.");
            QVERIFY(connections != nil);
            QCOMPARE(connections.count, includeImmediateReply ? 1 : 0);
            if (!discardReplies) {
                [lateService replyToConnectionRequest];
                QVERIFY(lateConnection.invalidated);
            }
            QCOMPARE(connections.count, includeImmediateReply ? 1 : 0);
            if (includeImmediateReply) {
                QVERIFY(connections.firstObject == (NSXPCConnection *)immediateConnection);
                QVERIFY(!immediateConnection.invalidated);
            }
            connections = nil;
        }
        if (includeImmediateReply) {
            QVERIFY(weakConnections == nil);
        }

        if (!discardReplies) {
            [laterService replyToConnectionRequest];
            QVERIFY(laterConnection.invalidated);
        }
    }

    void emptySetupInputsReturnImmediately()
    {
        QElapsedTimer elapsed;
        elapsed.start();
        const auto services = OCC::Mac::FileProviderXPCUtils::getFileProviderServices(@[]);
        const auto connections = OCC::Mac::FileProviderXPCUtils::connectToFileProviderServices(@[]);
        QVERIFY(elapsed.elapsed() < backgroundThreadTimeoutMs);
        QCOMPARE(services.count, 0);
        QCOMPARE(connections.count, 0);
    }

    void serviceLookupRejectsErrorsAndMissingServices_data()
    {
        QTest::addColumn<bool>("hasError");
        QTest::newRow("missing service") << false;
        QTest::newRow("lookup error") << true;
    }

    void serviceLookupRejectsErrorsAndMissingServices()
    {
        QFETCH(bool, hasError);
        const auto manager = [TestFileProviderManager new];
        const auto service = [TestFileProviderService new];
        service.name = communicationServiceName;
        if (hasError) {
            manager.service = (NSFileProviderService *)service;
            manager.serviceError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        }

        const auto services = OCC::Mac::FileProviderXPCUtils::getFileProviderServices(@[ (NSFileProviderManager *)manager ]);
        QVERIFY(services != nil);
        QVERIFY(![services isKindOfClass:NSMutableArray.class]);
        QCOMPARE(services.count, 0);
    }

    void connectionLookupCollectsOnlySuccessfulCommunicationServices()
    {
        const auto connection = [TestXPCConnection new];
        const auto otherConnection = [TestXPCConnection new];
        const auto failedConnection = [TestXPCConnection new];
        const auto successfulService = [TestFileProviderService new];
        successfulService.connection = (NSXPCConnection *)connection;
        const auto otherSuccessfulService = [TestFileProviderService new];
        otherSuccessfulService.connection = (NSXPCConnection *)otherConnection;
        const auto failedService = [TestFileProviderService new];
        failedService.connection = (NSXPCConnection *)failedConnection;
        failedService.connectionError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
        const auto missingConnectionService = [TestFileProviderService new];
        const auto unrelatedService = [TestFileProviderService new];
        unrelatedService.deferConnectionReply = YES;

        const auto connections = OCC::Mac::FileProviderXPCUtils::connectToFileProviderServices(@[
            @{communicationServiceName : (NSFileProviderService *)successfulService},
            @{communicationServiceName : (NSFileProviderService *)otherSuccessfulService},
            @{communicationServiceName : (NSFileProviderService *)failedService},
            @{communicationServiceName : (NSFileProviderService *)missingConnectionService},
            @{@"unrelated-service" : (NSFileProviderService *)unrelatedService}
        ]);

        QCOMPARE(connections.count, 2);
        QVERIFY(![connections isKindOfClass:NSMutableArray.class]);
        QVERIFY([connections containsObject:(NSXPCConnection *)connection]);
        QVERIFY([connections containsObject:(NSXPCConnection *)otherConnection]);
        QVERIFY(![connections containsObject:(NSXPCConnection *)failedConnection]);
        QVERIFY(!connection.invalidated);
        QVERIFY(!otherConnection.invalidated);
        QVERIFY(failedConnection.invalidated);
        QVERIFY(unrelatedService.pendingConnectionReply == nil);
    }

    void fileProviderServerUrlUsesAceHostname()
    {
        const auto url = QUrl(u"https://bücher.com"_s);

        QCOMPARE(OCC::Mac::FileProviderXPCUtils::urlForFileProviderXPC(url), u"https://xn--bcher-kva.com"_s);
        QCOMPARE(OCC::Mac::FileProviderXPCUtils::urlForFileProviderXPC(QUrl(u"https://xn--bcher-kva.com/nextcloud"_s)),
                 u"https://xn--bcher-kva.com/nextcloud"_s);
    }

    void fileProviderServerUrlPreservesOtherComponents()
    {
        const auto url = QUrl(u"https://bücher.com@bücher.com:8443/nextcloud/bücher.com/space%20name/%25/ü?q=%25#section"_s);
        const auto original = url.toString();
        const QString originalAuthority = url.scheme() + u"://"_s + url.authority();

        QVERIFY(original.startsWith(originalAuthority));
        QCOMPARE(OCC::Mac::FileProviderXPCUtils::urlForFileProviderXPC(url),
                 u"https://bücher.com@xn--bcher-kva.com:8443"_s + original.mid(originalAuthority.size()));
    }

    void fileProviderServerUrlPreservesEscapedUsername()
    {
        const auto url = QUrl(u"https://a%2Fb@bücher.com/nc"_s);

        QCOMPARE(OCC::Mac::FileProviderXPCUtils::urlForFileProviderXPC(url), u"https://a%2Fb@xn--bcher-kva.com/nc"_s);
    }

    void fileProviderServerUrlLeavesAsciiHostsUntouched()
    {
        for (const auto &urlString :
             {u"https://example.com/path%20name"_s, u"https://192.0.2.10:8443/nextcloud"_s, u"https://[2001:db8::10]:8443/nextcloud"_s}) {
            const auto url = QUrl(urlString);
            QCOMPARE(OCC::Mac::FileProviderXPCUtils::urlForFileProviderXPC(url), url.toString());
        }
    }

    void authenticationSendsAceHostnameToFileProvider()
    {
        installDomainLookupMocks();
        const auto accountState = addTestAccount(u"registered-domain"_s, QUrl(u"https://bücher.com/nextcloud"_s));
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto remoteService = [TestClientCommunicationService new];
        remoteService.domainIdentifier = @"registered-domain";
        const auto connection = [TestXPCConnection new];
        connection.remoteService = remoteService;
        const auto service = [TestFileProviderService new];
        service.name = communicationServiceName;
        service.connection = (NSXPCConnection *)connection;
        manager.service = (NSFileProviderService *)service;

        OCC::Mac::FileProviderXPC owner;
        owner.connectToFileProviderDomains();
        QVERIFY(connection.resumed);
        QVERIFY(accountState->account()->url().toString() != u"https://xn--bcher-kva.com/nextcloud"_s);
        owner.authenticateFileProviderDomain(u"registered-domain"_s);
        QCOMPARE(QString::fromNSString(remoteService.serverUrl), u"https://xn--bcher-kva.com/nextcloud"_s);
    }

    void aRestartedExtensionGetsTheAccountAndIgnoreList()
    {
        installDomainLookupMocks();
        addTestAccount(u"registered-domain"_s);
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto firstExtension = serveExtension(manager);
        const auto firstConnection = (TestXPCConnection *)((TestFileProviderService *)manager.service).connection;

        OCC::Mac::FileProviderXPC owner;
        owner.connectToFileProviderDomains();
        const auto restartedExtension = serveExtension(manager);

        // While the first extension answers, the check leaves its connection alone.
        QVERIFY(QMetaObject::invokeMethod(&owner, "checkFileProviderDomains"));
        QVERIFY(restartedExtension.serverUrl == nil);
        QCOMPARE(domainManagerLookupCount, 1);

        firstExtension.suppressDomainIdentifierReply = YES;
        QVERIFY(QMetaObject::invokeMethod(&owner, "checkFileProviderDomains"));

        QCOMPARE(QString::fromNSString(restartedExtension.serverUrl), u"https://cloud.example.test"_s);
        QVERIFY(restartedExtension.ignoreList != nil);
        QVERIFY(firstConnection.invalidated);
    }

    void aDomainWithoutConnectionGetsTheAccount()
    {
        installDomainLookupMocks();
        addTestAccount(u"registered-domain"_s);
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager);

        OCC::Mac::FileProviderXPC owner;
        QVERIFY(QMetaObject::invokeMethod(&owner, "checkFileProviderDomains"));

        QCOMPARE(QString::fromNSString(extension.serverUrl), u"https://cloud.example.test"_s);
    }

    void anUnreachableDomainIsReconnectedOncePerPause()
    {
        installDomainLookupMocks();
        addTestAccount(u"registered-domain"_s);
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        manager.serviceError = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFeatureUnsupportedError userInfo:nil];

        OCC::Mac::FileProviderXPC owner;
        QVERIFY(!owner.fileProviderDomainReachable(u"registered-domain"_s));
        QCOMPARE(domainManagerLookupCount, 1);
        QVERIFY(!owner.fileProviderDomainReachable(u"registered-domain"_s));
        QCOMPARE(domainManagerLookupCount, 1);
    }

    void aRejectedPasswordIsNotSentToARestartedExtension()
    {
        installDomainLookupMocks();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager);
        accountState->handleInvalidCredentials();

        OCC::Mac::FileProviderXPC owner;
        QVERIFY(QMetaObject::invokeMethod(&owner, "checkFileProviderDomains"));

        QVERIFY(extension.serverUrl == nil);
        QVERIFY(extension.ignoreList != nil);
    }

    void aSignedOutAccountIsNotSentWhenReconfiguring()
    {
        installDomainLookupMocks();
        const auto accountState = addTestAccount(u"registered-domain"_s);
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager);
        accountState->handleInvalidCredentials();

        OCC::Mac::FileProviderXPC owner;
        owner.connectToFileProviderDomains();
        owner.authenticateFileProviderDomains();

        QVERIFY(extension.serverUrl == nil);
    }

    void anUnregisteredDomainStartsNoExtension()
    {
        installDomainLookupMocks();
        addTestAccount(u"removed-domain"_s);
        discoveredDomains = @[];

        OCC::Mac::FileProviderXPC owner;
        QVERIFY(QMetaObject::invokeMethod(&owner, "checkFileProviderDomains"));

        // With a nil domain, macOS hands out the default domain's manager and launches an extension for it.
        QCOMPARE(domainManagerLookupCount, 0);
    }

    void anExtensionBusyWithTheNewAccountIsReachable()
    {
        installDomainLookupMocks();
        addTestAccount(u"registered-domain"_s);
        const auto manager = installRegisteredDomain();
        manager.synchronousServiceReply = YES;
        const auto extension = serveExtension(manager);
        extension.busyAfterAccountConfiguration = YES;

        OCC::Mac::FileProviderXPC owner;

        QVERIFY(owner.fileProviderDomainReachable(u"registered-domain"_s));
        QCOMPARE(QString::fromNSString(extension.serverUrl), u"https://cloud.example.test"_s);
    }

    void concurrentServiceLookupsCanBeCollected()
    {
        constexpr auto managerCount = 128;
        NSMutableArray<NSFileProviderManager *> *const managers = NSMutableArray.array;
        NSMutableDictionary<NSString *, NSFileProviderService *> *const expectedServices = NSMutableDictionary.dictionary;

        for (auto index = 0; index < managerCount; ++index) {
            const auto service = [TestFileProviderService new];
            service.name = [NSString stringWithFormat:@"service-%d", index];

            const auto manager = [TestFileProviderManager new];
            manager.service = (NSFileProviderService *)service;
            [managers addObject:(NSFileProviderManager *)manager];
            expectedServices[service.name] = (NSFileProviderService *)service;
        }

        const auto services = OCC::Mac::FileProviderXPCUtils::getFileProviderServices(managers);
        QCOMPARE(services.count, managerCount);
        QVERIFY(![services isKindOfClass:NSMutableArray.class]);
        NSMutableSet<NSString *> *const resolvedNames = NSMutableSet.set;
        for (id const entry in services) {
            QVERIFY([entry isKindOfClass:NSDictionary.class]);
            NSDictionary<NSString *, NSFileProviderService *> *const serviceDictionary = entry;
            QCOMPARE(serviceDictionary.count, 1);
            NSString *const name = serviceDictionary.allKeys.firstObject;
            QVERIFY(expectedServices[name] != nil);
            QVERIFY(serviceDictionary[name] == expectedServices[name]);
            [resolvedNames addObject:name];
        }
        QCOMPARE(resolvedNames.count, managerCount);
    }

    void serviceWithoutNameIsIgnored()
    {
        const auto service = [TestFileProviderService new];
        const auto manager = [TestFileProviderManager new];
        manager.service = (NSFileProviderService *)service;

        const auto services = OCC::Mac::FileProviderXPCUtils::getFileProviderServices(@[ (NSFileProviderManager *)manager ]);
        QCOMPARE(services.count, 0);
    }

    void clientCommunicationDomainIdentifierFollowsARCLifetime()
    {
        __weak NSString *weakDomainIdentifier = nil;
        @autoreleasepool {
            const auto service = [TestClientCommunicationService new];
            const auto expectedIdentifier = u"domain-identifier-long-enough-for-ARC-lifetime"_s;
            service.domainIdentifier = expectedIdentifier.toNSString();

            const auto domainIdentifier = OCC::Mac::FileProviderXPCUtils::getFileProviderDomainIdentifier((NSObject<ClientCommunicationProtocol> *)service);
            weakDomainIdentifier = domainIdentifier;

            QCOMPARE(QString::fromNSString(domainIdentifier), expectedIdentifier);
        }
        QVERIFY(weakDomainIdentifier == nil);
    }

    void domainIdentifierRequestTimesOut()
    {
        const auto service = [TestClientCommunicationService new];
        service.suppressDomainIdentifierReply = YES;

        const auto domainIdentifier = OCC::Mac::FileProviderXPCUtils::getFileProviderDomainIdentifier((NSObject<ClientCommunicationProtocol> *)service);

        QVERIFY(domainIdentifier == nil);
    }

    void clientCommunicationConnectionValuesHaveOneRetain()
    {
        BOOL serviceDeallocated = NO;
        BOOL connectionDeallocated = NO;
        @autoreleasepool {
            auto clientCommConnections = OCC::Mac::FileProviderXPCUtils::ClientCommunicationConnections{};
            @autoreleasepool {
                const auto service = [TestClientCommunicationService new];
                service.domainIdentifier = @"domain-id";
                service.deallocatedFlag = &serviceDeallocated;

                const auto connection = [TestXPCConnection new];
                connection.remoteService = service;
                connection.deallocatedFlag = &connectionDeallocated;
                const auto connections = [[NSMutableArray alloc] initWithObjects:(NSXPCConnection *)connection, nil];

                clientCommConnections = OCC::Mac::FileProviderXPCUtils::processClientCommunicationConnections(connections, nullptr);
            }
            QVERIFY(!serviceDeallocated);
            QVERIFY(!connectionDeallocated);
            QCOMPARE(clientCommConnections.size(), 1);
            const auto clientCommConnection = clientCommConnections.value(QStringLiteral("domain-id"));
            const auto returnedService = (__bridge_transfer NSObject *)clientCommConnection.clientCommunicationService;
            const auto returnedConnection = (__bridge_transfer TestXPCConnection *)clientCommConnection.xpcConnection;
            QVERIFY(returnedService != nil);
            QVERIFY(returnedConnection.resumed);
            [returnedConnection invalidate];
        }
        QVERIFY(serviceDeallocated);
        QVERIFY(connectionDeallocated);
    }

    void nilDomainIdentifierInvalidatesConnectionAndReleasesService()
    {
        __weak TestClientCommunicationService *weakService = nil;
        __weak TestXPCConnection *weakConnection = nil;
        @autoreleasepool {
            const auto service = [TestClientCommunicationService new];
            service.domainIdentifier = nil;
            weakService = service;

            const auto connection = [TestXPCConnection new];
            connection.remoteService = service;
            weakConnection = connection;
            const auto connections = [[NSMutableArray alloc] initWithObjects:(NSXPCConnection *)connection, nil];
            const auto clientCommConnections = OCC::Mac::FileProviderXPCUtils::processClientCommunicationConnections(connections, nullptr);

            QCOMPARE(clientCommConnections.size(), 0);
            QVERIFY(connection.invalidated);
        }
        QVERIFY(weakService == nil);
        QVERIFY(weakConnection == nil);
    }

    void duplicateDomainIdentifierInvalidatesDuplicateConnectionAndReleasesService()
    {
        __weak TestClientCommunicationService *weakFirstService = nil;
        __weak TestXPCConnection *weakFirstConnection = nil;
        __weak TestClientCommunicationService *weakDuplicateService = nil;
        __weak TestXPCConnection *weakDuplicateConnection = nil;
        @autoreleasepool {
            const auto firstService = [TestClientCommunicationService new];
            firstService.domainIdentifier = @"domain-id";
            weakFirstService = firstService;

            const auto firstConnection = [TestXPCConnection new];
            firstConnection.remoteService = firstService;
            weakFirstConnection = firstConnection;

            const auto duplicateService = [TestClientCommunicationService new];
            duplicateService.domainIdentifier = @"domain-id";
            weakDuplicateService = duplicateService;

            const auto duplicateConnection = [TestXPCConnection new];
            duplicateConnection.remoteService = duplicateService;
            weakDuplicateConnection = duplicateConnection;
            const auto connections = [[NSMutableArray alloc] initWithObjects:(NSXPCConnection *)firstConnection, (NSXPCConnection *)duplicateConnection, nil];
            const auto clientCommConnections = OCC::Mac::FileProviderXPCUtils::processClientCommunicationConnections(connections, nullptr);

            QCOMPARE(clientCommConnections.size(), 1);
            QVERIFY(duplicateConnection.invalidated);
            const auto clientCommConnection = clientCommConnections.value(QStringLiteral("domain-id"));
            const auto returnedService = (__bridge_transfer NSObject *)clientCommConnection.clientCommunicationService;
            const auto returnedConnection = (__bridge_transfer TestXPCConnection *)clientCommConnection.xpcConnection;
            QVERIFY(returnedService != nil);
            [returnedConnection invalidate];
        }
        QVERIFY(weakFirstService == nil);
        QVERIFY(weakFirstConnection == nil);
        QVERIFY(weakDuplicateService == nil);
        QVERIFY(weakDuplicateConnection == nil);
    }

    void xpcOwnerReleasesConnectionsAndServicesOnTeardown_data()
    {
        QTest::addColumn<bool>("reconnect");
        QTest::newRow("reconnect") << true;
        QTest::newRow("owner destruction") << false;
    }

    void xpcOwnerReleasesConnectionsAndServicesOnTeardown()
    {
        QFETCH(bool, reconnect);
        installDomainLookupMocks();
        auto owner = std::make_unique<OCC::Mac::FileProviderXPC>();
        __weak TestClientCommunicationService *weakService = nil;
        __weak TestXPCConnection *weakConnection = nil;
        __block auto invalidationCount = 0;
        @autoreleasepool {
            const auto manager = installRegisteredDomain(u"owner-domain"_s);
            manager.synchronousServiceReply = YES;
            const auto remoteService = [TestClientCommunicationService new];
            remoteService.domainIdentifier = @"owner-domain";
            weakService = remoteService;
            const auto connection = [TestXPCConnection new];
            connection.remoteService = remoteService;
            connection.invalidationObserver = ^{ ++invalidationCount; };
            weakConnection = connection;
            const auto service = [TestFileProviderService new];
            service.name = communicationServiceName;
            service.connection = (NSXPCConnection *)connection;
            manager.service = (NSFileProviderService *)service;

            owner->connectToFileProviderDomains();
            QVERIFY(connection.resumed);
            QVERIFY(!connection.invalidated);
            manager.service = nil;
        }
        @autoreleasepool {
            QVERIFY(weakService != nil);
            QVERIFY(weakConnection != nil);
        }

        @autoreleasepool {
            if (reconnect) {
                discoveredDomains = @[];
                discoveredManagers = @{};
                owner->connectToFileProviderDomains();
            } else {
                owner.reset();
            }
        }
        QCOMPARE(invalidationCount, 1);
        QVERIFY(weakService == nil);
        QVERIFY(weakConnection == nil);
    }

    void configureXPCFromBackgroundThreadUsesFileProviderThread()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }

        auto *const fileProvider = OCC::Mac::FileProvider::instance();
        std::atomic_bool configured = false;

        std::thread backgroundThread([fileProvider, &configured] {
            fileProvider->configureXPC();
            configured.store(true, std::memory_order_release);
        });

        const auto configuredInTime = waitForBackgroundThread(configured);
        backgroundThread.join();

        QVERIFY(configuredInTime);
        QVERIFY(fileProvider->xpc());
        QCOMPARE(fileProvider->xpc()->thread(), QThread::currentThread());
    }

    void dirtyUserDataCheckFromBackgroundThreadReturnsUnknownWhenDomainIsMissing()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }

        auto *const fileProvider = OCC::Mac::FileProvider::instance();
        std::optional<bool> hasDirtyUserData;
        std::atomic_bool completed = false;

        std::thread backgroundThread([fileProvider, &hasDirtyUserData, &completed] {
            hasDirtyUserData = fileProvider->fileProviderDomainHasDirtyUserData("missing-domain"_L1);
            completed.store(true, std::memory_order_release);
        });

        const auto completedInTime = waitForBackgroundThread(completed);
        backgroundThread.join();

        QVERIFY(completedInTime);
        QVERIFY(!hasDirtyUserData.has_value());
    }

    void passwordDeletionReturnsConfirmedReply()
    {
        const auto service = [TestClientCommunicationService new];
        service.passwordDeletionReply = YES;

        const auto deleted = OCC::Mac::FileProviderXPCUtils::deletePassword((NSObject<ClientCommunicationProtocol> *)service, passwordDeletionReplyTimeout);

        QVERIFY(deleted.has_value());
        QVERIFY(*deleted);
        QCOMPARE(service.passwordDeletionRequestCount, NSUInteger{1});
    }

    void passwordDeletionReturnsFailedReply()
    {
        const auto service = [TestClientCommunicationService new];
        service.passwordDeletionReply = NO;

        const auto deleted = OCC::Mac::FileProviderXPCUtils::deletePassword((NSObject<ClientCommunicationProtocol> *)service, passwordDeletionReplyTimeout);

        QVERIFY(deleted.has_value());
        QVERIFY(!*deleted);
        QCOMPARE(service.passwordDeletionRequestCount, NSUInteger{1});
    }

    void passwordDeletionWithoutServiceReturnsUnknown()
    {
        const auto deleted = OCC::Mac::FileProviderXPCUtils::deletePassword(nil, passwordDeletionReplyTimeout);

        QVERIFY(!deleted.has_value());
    }

    void passwordDeletionWithoutReplyTimesOut()
    {
        const auto service = [TestClientCommunicationService new];
        service.suppressPasswordDeletionReply = YES;

        const auto deleted = OCC::Mac::FileProviderXPCUtils::deletePassword((NSObject<ClientCommunicationProtocol> *)service, passwordDeletionShortTimeout);

        QVERIFY(!deleted.has_value());
        QCOMPARE(service.passwordDeletionRequestCount, NSUInteger{1});
    }

    void latePasswordDeletionReplyAfterTimeoutIsIgnored()
    {
        BOOL serviceDeallocated = NO;
        @autoreleasepool {
            const auto service = [TestClientCommunicationService new];
            service.passwordDeletionReply = YES;
            service.passwordDeletionReplyDelay = std::chrono::duration<double>(latePasswordDeletionReplyDelay).count();
            service.deallocatedFlag = &serviceDeallocated;

            const auto deleted = OCC::Mac::FileProviderXPCUtils::deletePassword((NSObject<ClientCommunicationProtocol> *)service, passwordDeletionShortTimeout);

            QVERIFY(!deleted.has_value());
            QTRY_VERIFY_WITH_TIMEOUT(service.passwordDeletionReplied, backgroundThreadTimeoutMs);
        }
        QTRY_VERIFY_WITH_TIMEOUT(serviceDeallocated, backgroundThreadTimeoutMs);
    }

    void passwordDeletionForUnregisteredDomainReturnsUnknown()
    {
        if (!OCC::Mac::FileProvider::available()) {
            QSKIP("File Provider is unavailable on this macOS version.");
        }

        const auto domain = [[NSFileProviderDomain alloc] initWithIdentifier:@"unregistered-domain" displayName:@"Unregistered"];

        const auto deleted = OCC::Mac::FileProviderXPCUtils::deletePassword(domain, nullptr);

        QVERIFY(!deleted.has_value());
    }
};

QTEST_MAIN(TestFileProviderXPCUtils)
#include "testfileproviderxpcutils.moc"
