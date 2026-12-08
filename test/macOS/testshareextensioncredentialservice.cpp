/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "clientproxy.h"
#include "configfile.h"
#include "creds/webflowcredentials.h"
#include "macOS/ncshareextensioncredentialprovider.h"
#include "testhelper.h"

#include "../../shell_integration/MacOSX/NextcloudIntegration/ShareExt/ShareExtensionPeerRequirement.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QScopeGuard>
#include <QtTest>

#import <Security/Security.h>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

AccountStatePtr makeAccount(const QUrl &url, const QString &password = u"test-password"_s)
{
    const auto account = Account::create();
    account->setCredentials(new WebFlowCredentials(u"alice"_s, password));
    account->setDavUser(u"alice-id"_s);
    account->setUrl(url);
    return AccountStatePtr(new FakeAccountState(account));
}

void setTestState(const AccountStatePtr &state, AccountState::State status)
{
    static_cast<FakeAccountState *>(state.data())->setStateForTesting(status);
}

QJsonDocument parseReply(NSData *data)
{
    return QJsonDocument::fromJson(QByteArray::fromRawData(static_cast<const char *>(data.bytes), static_cast<qsizetype>(data.length)));
}

NCShareExtensionCredentialProvider *makeProvider(std::function<QList<AccountStatePtr>()> accounts)
{
    return [[NCShareExtensionCredentialProvider alloc] initWithAccountsProvider:std::move(accounts) systemProxySettings:^{ return @{}; }];
}
}

class TestShareExtensionCredentialService : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(configDirectory.isValid());
        QVERIFY(ConfigFile::setConfDir(configDirectory.path()));
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });
    }

    void accountListAndCredentialReply()
    {
        const auto state = makeAccount(QUrl(u"https://example.test/first"_s));
        const auto secondState = makeAccount(QUrl(u"https://example.test/second"_s));
        const auto disconnected = makeAccount(QUrl(u"https://offline.test"_s));
        setTestState(disconnected, AccountState::Disconnected);
        const auto insecure = makeAccount(QUrl(u"http://example.test"_s));
        const auto missingPassword = makeAccount(QUrl(u"https://passwordless.test"_s), QString());
        const QList<AccountStatePtr> accounts{state, secondState, disconnected, insecure, missingPassword};

        const auto provider = makeProvider([&accounts] {
            return accounts;
        });
        __block NSData *accountReply = nil;
        [provider listAccountsWithReply:^(NSData *data) { accountReply = data; }];
        QTRY_VERIFY(accountReply != nil);
        const auto visible = parseReply(accountReply).array();
        QCOMPARE(visible.size(), 2);
        const auto first = visible.at(0).toObject();
        const auto second = visible.at(1).toObject();
        QCOMPARE(first.keys(), (QStringList{u"displayName"_s, u"id"_s}));
        QCOMPARE(first.value(u"displayName"_s).toString(), u"alice@example.test/first"_s);
        QVERIFY(second.value(u"id"_s) != first.value(u"id"_s));

        const auto identifier = first.value(u"id"_s).toString().toNSString();
        __block NSData *credentialReply = nil;
        [provider credentialsForAccountIdentifier:identifier reply:^(NSData *data) { credentialReply = data; }];
        QTRY_VERIFY(credentialReply != nil);
        const auto credentials = parseReply(credentialReply).object();
        QCOMPARE(credentials.value(u"serverURL"_s).toString(), u"https://example.test/first"_s);
        QCOMPARE(credentials.value(u"username"_s).toString(), u"alice"_s);
        QCOMPARE(credentials.value(u"userID"_s).toString(), u"alice-id"_s);
        QCOMPARE(credentials.value(u"password"_s).toString(), u"test-password"_s);
        QVERIFY(!credentials.value(u"userAgent"_s).toString().isEmpty());
        QCOMPARE(credentials.value(u"canCreateLink"_s).toBool(), false);

        state->account()->setCapabilities({
            {u"files_sharing"_s,
             QVariantMap{
                 {u"api_enabled"_s, true},
                 {u"public"_s, QVariantMap{{u"enabled"_s, true}}},
             }},
        });
        credentialReply = nil;
        [provider credentialsForAccountIdentifier:identifier reply:^(NSData *data) { credentialReply = data; }];
        QTRY_VERIFY(credentialReply != nil);
        QCOMPARE(parseReply(credentialReply).object().value(u"canCreateLink"_s).toBool(), true);
    }

    void rejectsStaleAccountIdentifier()
    {
        const auto url = QUrl(u"https://example.test/cloud"_s);
        const auto state = makeAccount(url);
        QList<AccountStatePtr> accounts{state};
        const auto provider = makeProvider([&accounts] {
            return accounts;
        });
        __block NSData *accountReply = nil;
        [provider listAccountsWithReply:^(NSData *data) { accountReply = data; }];
        QTRY_VERIFY(accountReply != nil);
        const auto opaqueId = parseReply(accountReply).array().first().toObject().value(u"id"_s).toString();
        QVERIFY(!opaqueId.isEmpty());

        const auto identifier = opaqueId.toNSString();
        __block bool replied = false;
        __block NSData *credentialReply = nil;
        auto receiveCredentials = ^(NSData *data) {
            replied = true;
            credentialReply = data;
        };

        setTestState(state, AccountState::SignedOut);
        [provider credentialsForAccountIdentifier:identifier reply:receiveCredentials];
        QTRY_VERIFY(replied);
        QVERIFY(credentialReply == nil);

        setTestState(state, AccountState::Connected);
        state->account()->setUrl(QUrl(u"https://new.example.test/cloud"_s));
        replied = false;
        [provider credentialsForAccountIdentifier:identifier reply:receiveCredentials];
        QTRY_VERIFY(replied);
        QVERIFY(credentialReply == nil);

        accounts = {makeAccount(url)};
        replied = false;
        [provider credentialsForAccountIdentifier:identifier reply:receiveCredentials];
        QTRY_VERIFY(replied);
        QVERIFY(credentialReply == nil);

        accountReply = nil;
        [provider listAccountsWithReply:^(NSData *data) { accountReply = data; }];
        QTRY_VERIFY(accountReply != nil);
        const auto replacementId = parseReply(accountReply).array().first().toObject().value(u"id"_s).toString();
        QVERIFY(!replacementId.isEmpty());
        QVERIFY(replacementId != opaqueId);
    }

    void waitsForAccountsStillConnecting()
    {
        const auto url = QUrl(u"https://example.test/cloud"_s);
        const auto state = makeAccount(url);
        setTestState(state, AccountState::Disconnected);
        const auto provider = makeProvider([state] {
            return QList<AccountStatePtr>{state};
        });

        __block bool replied = false;
        __block NSData *accountReply = nil;
        auto receiveAccounts = ^(NSData *data) {
            replied = true;
            accountReply = data;
        };

        [provider listAccountsWithReply:receiveAccounts];
        QTRY_VERIFY(replied);
        QVERIFY(accountReply == nil);

        setTestState(state, AccountState::SignedOut);
        replied = false;
        [provider listAccountsWithReply:receiveAccounts];
        QTRY_VERIFY(replied);
        QVERIFY(accountReply != nil);
        QVERIFY(parseReply(accountReply).isArray());
        QVERIFY(parseReply(accountReply).array().isEmpty());

        setTestState(state, AccountState::Connected);
        replied = false;
        [provider listAccountsWithReply:receiveAccounts];
        QTRY_VERIFY(replied);
        QVERIFY(accountReply != nil);
        QCOMPARE(parseReply(accountReply).array().size(), 1);
    }

    void rechecksProxyPolicyBeforeReturningCredentials_data()
    {
        QTest::addColumn<QNetworkProxy::ProxyType>("accountType");
        QTest::addColumn<QNetworkProxy::ProxyType>("applicationType");
        QTest::addColumn<bool>("enforced");
        QTest::addColumn<QByteArray>("systemSettings");
        QTest::addColumn<bool>("returnsCredentials");

        const auto noProxy = QNetworkProxy::NoProxy;
        const auto system = QNetworkProxy::DefaultProxy;
        const auto http = QNetworkProxy::HttpProxy;
        const auto empty = QByteArray("{}");
        QTest::newRow("ordinary direct account") << noProxy << system << false << empty << true;
        QTest::newRow("disabled system proxy") << noProxy << system << false << QByteArray(R"({"HTTPEnable":0,"HTTPSEnable":false})") << true;
        QTest::newRow("system HTTPS proxy") << noProxy << system << false << QByteArray(R"({"HTTPSEnable":1})") << false;
        QTest::newRow("scoped PAC") << noProxy << system << false << QByteArray(R"({"__SCOPED__":{"en0":{"ProxyAutoConfigEnable":1}}})") << false;
        QTest::newRow("supplemental autodiscovery") << noProxy << system << false << QByteArray(R"({"__SUPPLEMENTAL__":[{"ProxyAutoDiscoveryEnable":1}]})")
                                                    << false;
        QTest::newRow("unavailable system settings") << noProxy << system << false << QByteArray() << false;
        QTest::newRow("follows system proxy") << system << system << false << QByteArray(R"({"HTTPSEnable":1})") << true;
        QTest::newRow("manual account proxy") << http << system << false << empty << false;
        QTest::newRow("enforced manual account proxy") << http << system << true << empty << false;
        QTest::newRow("enforced direct account") << noProxy << system << true << empty << false;
        QTest::newRow("inherited manual application proxy") << system << http << false << empty << false;
        QTest::newRow("inherited direct application proxy") << system << noProxy << false << empty << true;
    }

    void rechecksProxyPolicyBeforeReturningCredentials()
    {
        QFETCH(QNetworkProxy::ProxyType, accountType);
        QFETCH(QNetworkProxy::ProxyType, applicationType);
        QFETCH(bool, enforced);
        QFETCH(QByteArray, systemSettings);
        QFETCH(bool, returnsCredentials);

        const auto state = makeAccount(QUrl(u"https://example.test"_s));
        const auto settingsData = [NSData dataWithBytes:systemSettings.constData() length:static_cast<NSUInteger>(systemSettings.size())];
        NSDictionary *const proxySettings = systemSettings.isEmpty() ? nil : [NSJSONSerialization JSONObjectWithData:settingsData options:0 error:nullptr];
        const auto provider = [[NCShareExtensionCredentialProvider alloc] initWithAccountsProvider:[state] {
            return QList<AccountStatePtr>{state};
        }
            systemProxySettings:^{ return proxySettings; }];
        __block NSData *accountReply = nil;
        [provider listAccountsWithReply:^(NSData *data) { accountReply = data; }];
        QTRY_VERIFY(accountReply != nil);
        const auto identifier = parseReply(accountReply).array().first().toObject().value(u"id"_s).toString();
        QVERIFY(!identifier.isEmpty());

        const auto previousProxy = QNetworkProxy::applicationProxy();
        QSettings settings(ConfigFile().configFile(), QSettings::IniFormat);
        const auto restoreProxy = qScopeGuard([&] {
            QNetworkProxy::setApplicationProxy(previousProxy);
            settings.remove(QLatin1String(ClientProxy::proxyTypeC));
            settings.sync();
        });
        if (applicationType != QNetworkProxy::DefaultProxy) {
            settings.setValue(QLatin1String(ClientProxy::proxyTypeC), applicationType);
            settings.sync();
            QNetworkProxy::setApplicationProxy(QNetworkProxy(applicationType));
        }
        if (enforced) {
            ManagedProxySettings managed;
            managed.isEnforced = true;
            managed.typeEnforced = true;
            managed.proxyType = accountType;
            state->account()->applyManagedProxySettings(managed);
        } else {
            state->account()->setProxyType(accountType);
        }

        __block NSData *credentialReply = nil;
        [provider credentialsForAccountIdentifier:identifier.toNSString() reply:^(NSData *data) { credentialReply = data; }];
        QTRY_VERIFY(credentialReply != nil);
        const auto reply = parseReply(credentialReply).object();
        if (returnsCredentials) {
            QCOMPARE(reply.value(u"password"_s).toString(), u"test-password"_s);
        } else {
            QCOMPARE(reply, (QJsonObject{{u"unavailableReason"_s, u"proxy"_s}}));
        }
    }

    void rejectsDesktopOnlyCertificates()
    {
        const auto certificates = QSslCertificate::fromPath(u"e2etestsfakecert.pem"_s);
        QVERIFY(!certificates.isEmpty());
        QFile keyFile(u"e2etestsfakecertprivatekey.pem"_s);
        QVERIFY(keyFile.open(QFile::ReadOnly));
        const auto key = QSslKey(keyFile.readAll(), QSsl::Rsa);
        QVERIFY(!key.isNull());

        const auto state = makeAccount(QUrl(u"https://example.test"_s));
        const auto provider = makeProvider([state] {
            return QList<AccountStatePtr>{state};
        });
        __block NSData *accountReply = nil;
        [provider listAccountsWithReply:^(NSData *data) { accountReply = data; }];
        QTRY_VERIFY(accountReply != nil);
        const auto identifier = parseReply(accountReply).array().first().toObject().value(u"id"_s).toString().toNSString();
        QVERIFY(identifier.length > 0);

        state->account()->addApprovedCerts(certificates);
        __block NSData *credentialReply = nil;
        auto receiveCredentials = ^(NSData *data) { credentialReply = data; };
        [provider credentialsForAccountIdentifier:identifier reply:receiveCredentials];
        QTRY_VERIFY(credentialReply != nil);
        QCOMPARE(parseReply(credentialReply).object(), (QJsonObject{{u"unavailableReason"_s, u"certificateTrust"_s}}));

        state->account()->setCredentials(new WebFlowCredentials(u"alice"_s, u"test-password"_s, certificates.first(), key));
        credentialReply = nil;
        [provider credentialsForAccountIdentifier:identifier reply:receiveCredentials];
        QTRY_VERIFY(credentialReply != nil);
        QCOMPARE(parseReply(credentialReply).object(), (QJsonObject{{u"unavailableReason"_s, u"clientCertificate"_s}}));
    }

    void peerRequirementPinsOneSignedIdentity()
    {
        NSString *const identifier = @"com.example.desktop.ShareExt";
        NSString *const team = @"ABCDE12345";
        NSString *const releaseRequirement = NCShareExtensionPeerRequirement(identifier, team, NO);

        SecRequirementRef parsed = nullptr;
        QCOMPARE(SecRequirementCreateWithString((__bridge CFStringRef)releaseRequirement, kSecCSDefaultFlags, &parsed), errSecSuccess);
        CFRelease(parsed);

        QVERIFY([releaseRequirement containsString:@"anchor apple generic and identifier \"com.example.desktop.ShareExt\""]);
        QVERIFY([releaseRequirement containsString:@"entitlement[\"com.apple.developer.team-identifier\"] = \"ABCDE12345\""]);
        QVERIFY([releaseRequirement containsString:@"certificate leaf[subject.OU] = \"ABCDE12345\""]);
        QVERIFY(![releaseRequirement containsString:@"1.2.840.113635.100.6.1.12"]);
        QVERIFY([NCShareExtensionPeerRequirement(identifier, team, YES) containsString:@"1.2.840.113635.100.6.1.12"]);
    }

private:
    QTemporaryDir configDirectory;
};

QTEST_MAIN(TestShareExtensionCredentialService)
#include "testshareextensioncredentialservice.moc"
