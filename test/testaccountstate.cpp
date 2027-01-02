/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountstate.h"
#include "pushnotifications.h"
#include "pushnotificationstestutils.h"
#include "syncenginetestutils.h"

#include <QSignalSpy>
#include <QStandardPaths>
#include <QTest>

#include <memory>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

// Distinct from the default 12345 used by PushNotificationsTest, so both can run in parallel.
constexpr quint16 webSocketPort = 12346;

// Counts the checks dispatched by AccountState.
class ConnectivityCountingAccountState : public AccountState
{
public:
    explicit ConnectivityCountingAccountState(const AccountPtr &account)
        : AccountState(account)
    {
    }

    void checkConnectivity() override
    {
        ++checkConnectivityCount;
    }

    // Records a failed check, which starts the retry backoff.
    void failConnectivityCheck()
    {
        slotConnectionValidatorResult(ConnectionValidator::Timeout, {});
    }

    int checkConnectivityCount = 0;
};

AccountPtr createPushAccount(const quint16 port = webSocketPort)
{
    auto account = FakeWebSocketServer::createAccount(u"admin"_s, u"password"_s, QUrl(u"http://localhost"_s), QUrl(u"ws://localhost:%1"_s.arg(port)));

    // Becoming Connected fetches navigation apps; answer every request without a server.
    auto qnam = new FakeQNAM({});
    qnam->setOverride([qnam](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
        return new FakeErrorReply(operation, request, qnam, 404);
    });
    account->setCredentials(new FakeCredentials{qnam});
    return account;
}

}

class TestAccountState : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
    }

    // The account wizard sets capabilities before the account is added, so push can be ready first.
    void disconnectedAccountWithReadyPushChecksConnectivityOnCreation()
    {
        FakeWebSocketServer fakeServer(webSocketPort);
        const auto account = createPushAccount();
        QVERIFY(fakeServer.authenticateAccount(account));
        QVERIFY(account->pushNotifications()->isReady());

        ConnectivityCountingAccountState accountState(account);
        QCOMPARE(accountState.state(), AccountState::Disconnected);

        QTRY_COMPARE(accountState.checkConnectivityCount, 1);
    }

    void disconnectedAccountWithReadyPushChecksConnectivityOnPeriodicCheck()
    {
        FakeWebSocketServer fakeServer(webSocketPort);
        const auto account = createPushAccount();
        QVERIFY(fakeServer.authenticateAccount(account));

        ConnectivityCountingAccountState accountState(account);
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        const auto checksAfterCreation = accountState.checkConnectivityCount;

        accountState.systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);

        QCOMPARE(accountState.state(), AccountState::Disconnected);
        QCOMPARE(accountState.checkConnectivityCount, checksAfterCreation + 1);
    }

    void networkChangeChecksConnectivityDuringRetryBackoff()
    {
        ConnectivityCountingAccountState accountState(Account::create());
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        accountState.failConnectivityCheck();
        QCOMPARE(accountState.state(), AccountState::NetworkError);
        const auto checksAfterFailure = accountState.checkConnectivityCount;

        // The periodic check waits for the backoff to expire.
        QVERIFY(QMetaObject::invokeMethod(&accountState, "slotCheckConnection"));
        QCOMPARE(accountState.checkConnectivityCount, checksAfterFailure);

        accountState.systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        QCOMPARE(accountState.checkConnectivityCount, checksAfterFailure + 1);

        QVERIFY(QMetaObject::invokeMethod(&accountState, "slotCheckConnection"));
        QCOMPARE(accountState.checkConnectivityCount, checksAfterFailure + 1);
    }

    void networkChangeChecksConnectivityWhenBackoffStartsBeforeDispatch()
    {
        ConnectivityCountingAccountState accountState(Account::create());
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        const auto initialChecks = accountState.checkConnectivityCount;

        accountState.systemOnlineConfigurationChanged();
        accountState.failConnectivityCheck();
        QCOMPARE(accountState.state(), AccountState::NetworkError);

        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        QCOMPARE(accountState.checkConnectivityCount, initialChecks + 1);
    }

    void networkChangeChecksConnectivityAfterInFlightCheckFails()
    {
        const auto accountState = QExplicitlySharedDataPointer(new ConnectivityCountingAccountState(Account::create()));
        QCoreApplication::sendPostedEvents(accountState.data(), QEvent::MetaCall);
        const auto initialChecks = accountState->checkConnectivityCount;
        auto validator = std::make_unique<ConnectionValidator>(AccountStatePtr(accountState.data()), QStringList{});
        accountState->_connectionValidator = validator.get();

        accountState->systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(accountState.data(), QEvent::MetaCall);
        QCOMPARE(accountState->checkConnectivityCount, initialChecks);
        accountState->systemOnlineConfigurationChanged();

        accountState->failConnectivityCheck();
        validator.reset();
        QCoreApplication::sendPostedEvents(accountState.data(), QEvent::MetaCall);
        QCOMPARE(accountState->checkConnectivityCount, initialChecks + 1);
    }

    void pendingNetworkRetryDoesNotSignInAfterSslError()
    {
        const auto accountState = QExplicitlySharedDataPointer(new ConnectivityCountingAccountState(Account::create()));
        QCoreApplication::sendPostedEvents(accountState.data(), QEvent::MetaCall);
        accountState->failConnectivityCheck();
        QCOMPARE(accountState->state(), AccountState::NetworkError);
        const auto initialChecks = accountState->checkConnectivityCount;
        auto validator = std::make_unique<ConnectionValidator>(AccountStatePtr(accountState.data()), QStringList{});
        accountState->_connectionValidator = validator.get();

        accountState->systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(accountState.data(), QEvent::MetaCall);
        QCOMPARE(accountState->checkConnectivityCount, initialChecks);

        accountState->slotConnectionValidatorResult(ConnectionValidator::SslError, {});
        QCOMPARE(accountState->state(), AccountState::SignedOut);
        validator.reset();

        QVERIFY(QMetaObject::invokeMethod(accountState.data(), "slotCheckConnection"));
        QCOMPARE(accountState->state(), AccountState::SignedOut);

        QCoreApplication::sendPostedEvents(accountState.data(), QEvent::MetaCall);
        QCOMPARE(accountState->state(), AccountState::SignedOut);
        QCOMPARE(accountState->checkConnectivityCount, initialChecks);
    }

    void connectedAccountWithReadyPushSkipsPeriodicCheck()
    {
        FakeWebSocketServer fakeServer(webSocketPort);
        const auto account = createPushAccount();
        ConnectivityCountingAccountState accountState(account);

        // Push becoming ready after the account state exists marks it Connected.
        const auto socket = fakeServer.authenticateAccount(account);
        QVERIFY(socket);
        QCOMPARE(accountState.state(), AccountState::Connected);
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        const auto checksWhileConnected = accountState.checkConnectivityCount;

        accountState.systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        QCOMPARE(accountState.checkConnectivityCount, checksWhileConnected);

        // Control: the same trigger checks again once push is lost.
        QSignalSpy pushDisabledSpy(account.data(), &Account::pushNotificationsDisabled);
        socket->abort();
        QVERIFY(pushDisabledSpy.wait());
        QVERIFY(!account->pushNotifications()->isReady());

        accountState.systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        QCOMPARE(accountState.checkConnectivityCount, checksWhileConnected + 1);
    }

    void signedOutAccountWithReadyPushSkipsPeriodicCheck()
    {
        FakeWebSocketServer fakeServer(webSocketPort);
        const auto account = createPushAccount();
        ConnectivityCountingAccountState accountState(account);
        QVERIFY(fakeServer.authenticateAccount(account));
        QCOMPARE(accountState.state(), AccountState::Connected);
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);

        accountState.signOutByUi();
        QCOMPARE(accountState.state(), AccountState::SignedOut);
        const auto checksAfterSignOut = accountState.checkConnectivityCount;

        accountState.systemOnlineConfigurationChanged();
        QCoreApplication::sendPostedEvents(&accountState, QEvent::MetaCall);
        QCOMPARE(accountState.checkConnectivityCount, checksAfterSignOut);
    }

    void pushReadyDoesNotMarkConnectedWhileConnectionValidatorIsActive()
    {
        constexpr quint16 port = webSocketPort + 1;
        FakeWebSocketServer fakeServer(port);
        const auto account = createPushAccount(port);
        const auto accountState = QExplicitlySharedDataPointer(new ConnectivityCountingAccountState(account));
        auto validator = std::make_unique<ConnectionValidator>(AccountStatePtr(accountState.data()), QStringList{});
        accountState->_connectionValidator = validator.get();

        // Push becoming ready while ConnectionValidator is still validating (including E2EE init)
        // must not transition the account to Connected prematurely.
        QVERIFY(fakeServer.authenticateAccount(account));
        QCOMPARE(accountState->state(), AccountState::Disconnected);

        // Once ConnectionValidator finishes, AccountState transitions to Connected normally.
        accountState->slotConnectionValidatorResult(ConnectionValidator::Connected, {});
        validator.reset();
        QCOMPARE(accountState->state(), AccountState::Connected);
    }

    void pushReadyDoesNotMarkConnectedWhileWaitingForCredentials()
    {
        constexpr quint16 port = webSocketPort + 2;
        FakeWebSocketServer fakeServer(port);
        const auto account = createPushAccount(port);
        ConnectivityCountingAccountState accountState(account);
        accountState._waitingForNewCredentials = true;

        QVERIFY(fakeServer.authenticateAccount(account));
        QCOMPARE(accountState.state(), AccountState::Disconnected);
    }
};

QTEST_MAIN(TestAccountState)
#include "testaccountstate.moc"
