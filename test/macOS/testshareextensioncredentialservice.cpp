/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "creds/webflowcredentials.h"
#include "macOS/ncshareextensioncredentialprovider.h"
#include "testhelper.h"

#include "../../shell_integration/MacOSX/NextcloudIntegration/ShareExt/ShareExtensionPeerRequirement.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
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

}

class TestShareExtensionCredentialService : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void accountListAndCredentialReply()
    {
        const auto state = makeAccount(QUrl(u"https://example.test/first"_s));
        const auto secondState = makeAccount(QUrl(u"https://example.test/second"_s));
        const auto disconnected = makeAccount(QUrl(u"https://offline.test"_s));
        setTestState(disconnected, AccountState::Disconnected);
        const auto insecure = makeAccount(QUrl(u"http://example.test"_s));
        const auto missingPassword = makeAccount(QUrl(u"https://passwordless.test"_s), QString());
        const QList<AccountStatePtr> accounts{state, secondState, disconnected, insecure, missingPassword};

        const auto provider = [[NCShareExtensionCredentialProvider alloc] initWithAccountsProvider:[&accounts] {
            return accounts;
        }];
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
        const auto provider = [[NCShareExtensionCredentialProvider alloc] initWithAccountsProvider:[&accounts] {
            return accounts;
        }];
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
        const auto provider = [[NCShareExtensionCredentialProvider alloc] initWithAccountsProvider:[state] {
            return QList<AccountStatePtr>{state};
        }];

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
};

QTEST_MAIN(TestShareExtensionCredentialService)
#include "testshareextensioncredentialservice.moc"
