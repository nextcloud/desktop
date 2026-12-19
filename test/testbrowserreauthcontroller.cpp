/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/accountmanager.h"
#include "gui/creds/webflowcredentials.h"
#include "gui/systray.h"
#include "gui/tray/usermodel.h"
#include "gui/wizard/browserreauthcontroller.h"
#include "syncenginetestutils.h"
#include "theme.h"

#include <QCoreApplication>
#include <QDesktopServices>
#include <QEvent>
#include <QGuiApplication>
#include <QJsonDocument>
#include <QJsonObject>
#include <QPointer>
#include <QQmlApplicationEngine>
#include <QQmlComponent>
#include <QQmlEngine>
#include <QQuickWindow>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTest>
#include <QUrlQuery>

#include <algorithm>
#include <memory>

using namespace OCC;
using namespace Qt::StringLiterals;

class BrowserOpeningHandler : public QObject
{
    Q_OBJECT

public Q_SLOTS:
    void openUrl(const QUrl &url)
    {
        Q_EMIT urlOpened(url);
    }

Q_SIGNALS:
    void urlOpened(const QUrl &url);
};

namespace {

class TestWebFlowCredentials final : public WebFlowCredentials
{
public:
    explicit TestWebFlowCredentials(QNetworkAccessManager *networkAccessManager)
        : WebFlowCredentials(QStringLiteral("old-user"), QStringLiteral("old-password"))
        , _networkAccessManager(networkAccessManager)
    {
    }

    [[nodiscard]] QNetworkAccessManager *createQNAM() const override
    {
        return _networkAccessManager;
    }

    void persist() override
    {
        ++_persistCount;
        _persistedUser = user();
        _persistedPassword = password();
    }

    [[nodiscard]] int persistCount() const
    {
        return _persistCount;
    }

    [[nodiscard]] QString persistedUser() const
    {
        return _persistedUser;
    }

    [[nodiscard]] QString persistedPassword() const
    {
        return _persistedPassword;
    }

private:
    QNetworkAccessManager *_networkAccessManager = nullptr;
    int _persistCount = 0;
    QString _persistedUser;
    QString _persistedPassword;
};

QQuickWindow *findBrowserReAuthWindow()
{
    const auto windows = QGuiApplication::topLevelWindows();
    const auto window = std::find_if(windows.cbegin(), windows.cend(), [](QWindow *window) {
        return window->property("controller").value<QObject *>() != nullptr;
    });
    return window == windows.cend() ? nullptr : qobject_cast<QQuickWindow *>(*window);
}

void configureSuccessfulLoginFlow(FakeQNAM *networkAccessManager, const QString &loginName = QStringLiteral("alice"))
{
    networkAccessManager->setOverride([networkAccessManager,
                                       loginName](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
        if (request.url().path() == QStringLiteral("/index.php/login/v2")) {
            const auto response = QJsonObject {
                {QStringLiteral("poll"), QJsonObject {
                                             {QStringLiteral("token"), QStringLiteral("poll-token")},
                                             {QStringLiteral("endpoint"), QStringLiteral("http://cloud.example/login/v2/poll")},
                                         }},
                {QStringLiteral("login"), QStringLiteral("http://cloud.example/login/v2/flow")},
            };
            return new FakeJsonReply(operation, request, networkAccessManager, 200, QJsonDocument(response));
        }

        if (request.url().path() == QStringLiteral("/login/v2/poll")) {
            const auto response = QJsonObject{
                {QStringLiteral("server"), QStringLiteral("http://cloud.example")},
                {QStringLiteral("loginName"), loginName},
                {QStringLiteral("appPassword"), QStringLiteral("app-password")},
            };
            return new FakeJsonReply(operation, request, networkAccessManager, 200, QJsonDocument(response));
        }

        return nullptr;
    });
}

} // namespace

class TestBrowserReAuthController : public QObject
{
    Q_OBJECT

    std::unique_ptr<FolderMan> _fm;

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);

        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", UserModel::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", Theme::instance());

        _fm.reset(new FolderMan{});

        Systray::instance()->createTrayEngine();
    }

    void cleanup()
    {
        QDesktopServices::unsetUrlHandler(QStringLiteral("http"));

        if (auto *window = findBrowserReAuthWindow()) {
            window->close();
        }
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    }

    void sharedWizardWindowDoesNotEnableMinimizationByDefault()
    {
        QQmlComponent component(
            Systray::instance()->trayEngine(),
            QUrl(QStringLiteral("qrc:/qml/src/gui/WizardStyledWindow.qml")));
        const auto window = std::unique_ptr<QObject>(component.create());

        QVERIFY2(window, qPrintable(component.errorString()));
        const auto quickWindow = qobject_cast<QQuickWindow *>(window.get());
        QVERIFY(quickWindow);
        QVERIFY(!quickWindow->flags().testFlag(Qt::WindowMinimizeButtonHint));
    }

    void replacesAndPersistsCredentialsThroughQmlWindow()
    {
        BrowserOpeningHandler browserOpeningHandler;
        QDesktopServices::setUrlHandler(
            QStringLiteral("http"),
            &browserOpeningHandler,
            "openUrl");
        QSignalSpy browserSpy(&browserOpeningHandler, &BrowserOpeningHandler::urlOpened);

        const auto account = AccountManager::createAccount();
        account->setUrl(QUrl(QStringLiteral("http://cloud.example")));
        auto *const networkAccessManager = new FakeQNAM({});
        const auto credentials = new TestWebFlowCredentials(networkAccessManager);
        configureSuccessfulLoginFlow(networkAccessManager, credentials->user());
        account->setCredentials(credentials);

        const auto registeredAccountCount = AccountManager::instance()->accounts().size();
        QSignalSpy askedSpy(credentials, &AbstractCredentials::asked);

        credentials->askFromUser();

        QQuickWindow *window = nullptr;
        QTRY_VERIFY_WITH_TIMEOUT((window = findBrowserReAuthWindow()) != nullptr, 5000);
        QVERIFY(window->flags().testFlag(Qt::WindowMinimizeButtonHint));
        QPointer<QQuickWindow> windowGuard(window);
        QTRY_COMPARE_WITH_TIMEOUT(browserSpy.count(), 1, 5000);

        if (askedSpy.isEmpty()) {
            QVERIFY(windowGuard);
            const auto controller = windowGuard->property("controller").value<QObject *>();
            QVERIFY(controller);
            QVERIFY(QMetaObject::invokeMethod(controller, "pollNow"));
        }

        QTRY_COMPARE_WITH_TIMEOUT(askedSpy.count(), 1, 5000);
        QCOMPARE(credentials->user(), u"old-user"_s);
        QCOMPARE(credentials->password(), QStringLiteral("app-password"));
        QCOMPARE(credentials->persistCount(), 1);
        QCOMPARE(credentials->persistedUser(), u"old-user"_s);
        QCOMPARE(credentials->persistedPassword(), QStringLiteral("app-password"));
        QCOMPARE(AccountManager::instance()->accounts().size(), registeredAccountCount);
        QTRY_VERIFY_WITH_TIMEOUT(windowGuard.isNull(), 5000);
    }

    void initialLoginCanOverridePrefilledName()
    {
        BrowserOpeningHandler browser;
        QDesktopServices::setUrlHandler(u"http"_s, &browser, "openUrl");
        QSignalSpy opened(&browser, &BrowserOpeningHandler::urlOpened);

        const auto account = AccountManager::createAccount();
        account->setUrl(QUrl(u"http://cloud.example"_s));
        const auto network = new FakeQNAM({});
        account->setServerVersion(u"30.0.0"_s);
        const auto credentials = new FakeCredentials(network);
        credentials->setUserName(u"suggested"_s);
        account->setCredentials(credentials);
        configureSuccessfulLoginFlow(network);

        Flow2Auth flow(account.data(), this);
        QSignalSpy result(&flow, &Flow2Auth::result);
        flow.start();
        QTRY_COMPARE(opened.size(), 1);
        QCOMPARE(QUrlQuery(flow.authorisationLink()).queryItemValue(u"user"_s), credentials->user());
        flow.slotPollNow();
        QTRY_COMPARE(result.size(), 1);
        QCOMPARE(result.first().at(0).value<Flow2Auth::Result>(), Flow2Auth::LoggedIn);
        QCOMPARE(result.first().at(2).toString(), u"alice"_s);
    }

    void reauthenticationRejectsAnotherLoginAndAllowsRetry_data()
    {
        QTest::addColumn<QString>("retryLogin");
        QTest::newRow("same spelling") << u"old-user"_s;
        QTest::newRow("different capitalization") << u"OLD-USER"_s;
    }

    void reauthenticationRejectsAnotherLoginAndAllowsRetry()
    {
        QFETCH(QString, retryLogin);
        BrowserOpeningHandler browser;
        QDesktopServices::setUrlHandler(u"http"_s, &browser, "openUrl");
        QSignalSpy opened(&browser, &BrowserOpeningHandler::urlOpened);

        const auto account = AccountManager::createAccount();
        const auto originalUrl = QUrl(u"http://old.example"_s);
        account->setUrl(originalUrl);
        const auto network = new FakeQNAM({});
        const auto credentials = new TestWebFlowCredentials(network);
        account->setCredentials(credentials);
        account->setDavUser(u"backend-id"_s);
        configureSuccessfulLoginFlow(network);

        BrowserReAuthController controller(account.data());
        QSignalSpy accepted(&controller, &BrowserReAuthController::credentialsReady);
        controller.start();
        QTRY_COMPARE(opened.size(), 1);
        controller.pollNow();
        QTRY_VERIFY(!controller.errorText().isEmpty() || controller.finished());
        QVERIFY(controller.errorText().contains(credentials->user()));
        QCOMPARE(accepted.size(), 0);
        QVERIFY(!controller.finished());
        QVERIFY(!controller.authPolling());
        QCOMPARE(account->url(), originalUrl);
        QCOMPARE(account->davUser(), u"backend-id"_s);

        configureSuccessfulLoginFlow(network, retryLogin);
        controller.openBrowserLogin();
        QTRY_COMPARE(opened.size(), 2);
        controller.pollNow();
        QTRY_VERIFY(controller.finished() || !controller.errorText().isEmpty());
        QCOMPARE(accepted.size(), 1);
        QCOMPARE(accepted.first().first().toString(), retryLogin);
        QVERIFY(controller.errorText().isEmpty());
        QCOMPARE(account->url(), QUrl(u"http://cloud.example"_s));
    }

    void closingQmlWindowCancelsWithoutReplacingCredentials()
    {
        const auto account = AccountManager::createAccount();
        account->setUrl(QUrl(QStringLiteral("http://cloud.example")));
        auto *const networkAccessManager = new FakeQNAM({});
        networkAccessManager->setOverride([networkAccessManager](
                                              QNetworkAccessManager::Operation operation,
                                              const QNetworkRequest &request,
                                              QIODevice *) -> QNetworkReply * {
            return new FakeHangingReply(operation, request, networkAccessManager);
        });
        auto *const credentials = new TestWebFlowCredentials(networkAccessManager);
        account->setCredentials(credentials);
        QSignalSpy askedSpy(credentials, &AbstractCredentials::asked);

        credentials->askFromUser();

        QQuickWindow *window = nullptr;
        QTRY_VERIFY_WITH_TIMEOUT((window = findBrowserReAuthWindow()) != nullptr, 5000);
        QPointer<QQuickWindow> windowGuard(window);

        QVERIFY(window->close());

        QTRY_COMPARE_WITH_TIMEOUT(askedSpy.count(), 1, 5000);
        QCOMPARE(credentials->user(), QStringLiteral("old-user"));
        QCOMPARE(credentials->password(), QStringLiteral("old-password"));
        QCOMPARE(credentials->persistCount(), 0);
        QTRY_VERIFY_WITH_TIMEOUT(windowGuard.isNull(), 5000);
    }

    void exposesAuthenticationErrorsToQml()
    {
        const auto account = AccountManager::createAccount();
        BrowserReAuthController controller(account.data());
        QSignalSpy errorSpy(&controller, &BrowserReAuthController::errorTextChanged);

        controller.slotAuthResult(Flow2Auth::Error, QStringLiteral("Authentication failed."), {}, {});

        QVERIFY(!controller.finished());
        QCOMPARE(controller.errorText(), QStringLiteral("Authentication failed."));
        QCOMPARE(errorSpy.count(), 1);
    }

    void keepsPollingWhenOpeningTheBrowserFails()
    {
        const auto account = AccountManager::createAccount();
        BrowserReAuthController controller(account.data());

        controller.slotStatusChanged(Flow2Auth::statusPollCountdown, 3);
        controller.slotAuthResult(Flow2Auth::NotSupported, {}, {}, {});

        QVERIFY(controller.authPolling());
        QVERIFY(!controller.busy());
        QVERIFY(!controller.finished());
        QVERIFY(!controller.errorText().isEmpty());
    }

    void cancellationFinishesWithoutCredentials()
    {
        const auto account = AccountManager::createAccount();
        BrowserReAuthController controller(account.data());
        QSignalSpy credentialsSpy(&controller, &BrowserReAuthController::credentialsReady);
        QSignalSpy cancelledSpy(&controller, &BrowserReAuthController::cancelled);

        controller.cancel();

        QVERIFY(controller.finished());
        QCOMPARE(credentialsSpy.count(), 0);
        QCOMPARE(cancelledSpy.count(), 1);
    }
};

QTEST_MAIN(TestBrowserReAuthController)
#include "testbrowserreauthcontroller.moc"
