/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "configfile.h"
#include "gui/connectionvalidator.h"
#include "gui/localnetworkpermission.h"
#include "gui/userinfo.h"
#include "networkjobs.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

#include <QJsonDocument>
#include <QMimeDatabase>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace OCC {

class ConnectionValidatorTestAccess
{
public:
    static void setLocalNetworkPermissionDenied(ConnectionValidator &validator, bool denied)
    {
        validator._localNetworkPermissionCheck = [denied](const QUrl &, QObject *, std::function<void(bool)> callback) {
            callback(denied);
        };
    }

    static void checkAfterServerDiscovery(AccountState &state, ConnectionValidator &validator, const QUrl &url)
    {
        FakeAccountState::attachValidator(state, validator);
        validator._isCheckingServerAndAuth = true;
        validator.slotStatusFound(url, {});
    }

    static void reportTimeout(ConnectionValidator &validator, const QUrl &url)
    {
        validator.slotJobTimeout(url);
    }
};

}

#ifdef BUILD_FILE_PROVIDER_MODULE
namespace
{

enum class DavResponse {
    Success,
    Redirect,
    Missing,
    Empty,
    FailedProperty,
    MalformedStatus,
    ConflictingStatuses,
    ConflictingProperties,
    FailedResource,
    OtherRoot,
    OtherOrigin,
    OtherProperty,
    MultipleResponses,
    Stale,
    MovedDuringEncryption,
};

class FileProviderTestCredentials : public FakeCredentials
{
public:
    using FakeCredentials::FakeCredentials;

    [[nodiscard]] QString authType() const override
    {
        return u"webflow"_s;
    }
};

}
#endif

class TestConnectionValidator : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDirectory;

#ifdef BUILD_FILE_PROVIDER_MODULE
    static AccountStatePtr fileProviderAccountState()
    {
        const auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example"_s));
        account->setDavUser(u"alice"_s);
        account->setFileProviderDomainIdentifier(u"registered-domain"_s);
        const auto network = new FakeQNAM({});
        network->setOverride([network](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeErrorReply(operation, request, network, 404);
        });
        account->setCredentials(new FileProviderTestCredentials(network));
        return AccountStatePtr(new AccountState(account));
    }
#endif

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDirectory.isValid());
        QVERIFY(ConfigFile::setConfDir(_configDirectory.path()));
    }

    void localNetworkPermissionFailureReplacesTimeout()
    {
        const auto account = Account::create();
        account->setUrl(QUrl(QStringLiteral("https://cloud.example")));
        const auto accountState = AccountStatePtr(new FakeAccountState(account));
        ConnectionValidator validator(accountState, {});
        ConnectionValidatorTestAccess::setLocalNetworkPermissionDenied(validator, true);
        QSignalSpy resultSpy(&validator, &ConnectionValidator::connectionResult);

        ConnectionValidatorTestAccess::reportTimeout(validator, account->url());

        QCOMPARE(resultSpy.count(), 1);
        const auto result = resultSpy.takeFirst();
        QCOMPARE(result.at(0).value<ConnectionValidator::Status>(), ConnectionValidator::Timeout);
        QCOMPARE(result.at(1).toStringList(), QStringList({LocalNetworkPermission::deniedError()}));
    }

    void validatesRequestedDavProperty_data()
    {
        QTest::addColumn<QByteArray>("xml");
        QTest::addColumn<bool>("valid");

        const auto document = R"(<d:multistatus xmlns:d="DAV:"><d:response>)"_ba;
        const auto end = "</d:response></d:multistatus>"_ba;
        const auto href = "<d:href>/files/alice%27s/</d:href>"_ba;
        const auto prop = "<d:propstat><d:prop><d:getlastmodified>Mon, 01 Jun 2026 12:00:00 GMT</d:getlastmodified></d:prop>"_ba;
        const auto ok = "<d:status>HTTP/1.1 200 OK</d:status>"_ba;
        const auto denied = "<d:status>HTTP/1.1 403 Forbidden</d:status>"_ba;
        const auto success = prop + ok + "</d:propstat>";
        const auto failure = prop + denied + "</d:propstat>";

        QTest::newRow("escaped path") << document + href + success + end << true;
        QTest::newRow("wrong namespace") << "<multistatus/>"_ba << false;
        QTest::newRow("wrong root") << R"(<d:response xmlns:d="DAV:"/>)"_ba << false;
        QTest::newRow("missing href") << document + success + end << false;
        QTest::newRow("query without path") << document + "<d:href>?version=1</d:href>" + success + end << false;
        QTest::newRow("invalid href") << document + "<d:href>/%zz</d:href>" + success + end << false;
        QTest::newRow("other origin") << document + "<d:href>https://other.example/files/alice%27s/</d:href>" + success + end << false;
        QTest::newRow("encoded separator") << document + "<d:href>/files%2Falice%27s/</d:href>" + success + end << false;
        QTest::newRow("multiple hrefs") << document + href + href + success + end << false;
        QTest::newRow("multiple responses") << document + href + success + "</d:response><d:response>" + href + success + end << false;
        QTest::newRow("resource failure") << document + href + denied + success + end << false;
        QTest::newRow("other property") << document + href + "<d:propstat><d:prop><d:getetag/></d:prop>" + ok + "</d:propstat>" + end << false;
        QTest::newRow("property failure") << document + href + failure + end << false;
        QTest::newRow("conflicting statuses") << document + href + prop + ok + denied + "</d:propstat>" + end << false;
        QTest::newRow("conflicting properties") << document + href + success + failure + end << false;
    }

    void validatesRequestedDavProperty()
    {
        QFETCH(QByteArray, xml);
        QFETCH(bool, valid);

        const auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example"_s));
        const auto network = new FakeQNAM({});
        account->setCredentials(new FakeCredentials(network));
        const auto target = QUrl(u"https://cloud.example/files/alice's"_s);
        network->setOverride([network, xml](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakePropfindReply(xml, operation, request, network);
        });

        const auto job = new PropfindJob(account, u"/"_s, this);
        job->setProperties({"getlastmodified"});
        QSignalSpy result(job, &PropfindJob::result);
        connect(job, &PropfindJob::result, this, [job, target, valid] {
            QCOMPARE(job->reply()->url(), target);
            QCOMPARE(job->reply()->request().rawHeader("Depth"), "0"_ba);
            QCOMPARE(job->hasSuccessfulDavProperty(u"getlastmodified"_s), valid);
        });
        job->startWithUrl(target);
        QTRY_COMPARE(result.count(), 1);
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    void pushDoesNotOverrideFileProviderValidation_data()
    {
        QTest::addColumn<bool>("askingCredentials");
        QTest::newRow("browser login pending") << true;
        QTest::newRow("changed URL on startup") << false;
    }

    void pushDoesNotOverrideFileProviderValidation()
    {
        QFETCH(bool, askingCredentials);
        ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto state = fileProviderAccountState();
        const auto account = state->account();
        if (askingCredentials) {
            state->handleInvalidCredentials();
        } else {
            account->setUrl(QUrl(u"https://cloud.example/moved"_s));
        }

        Q_EMIT account->pushNotificationsReady(account);
        QCOMPARE(state->state(), askingCredentials ? AccountState::AskingCredentials : AccountState::Disconnected);
    }

    void pendingDomainResetDoesNotDisconnectAccount()
    {
        ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto state = fileProviderAccountState();
        const auto account = state->account();
        Q_EMIT account->pushNotificationsReady(account);
        QVERIFY(state->isConnected());

        account->setDavUser(u"migrated-id"_s);
        QVERIFY(account->fileProviderDomainNeedsReset());
        QSignalSpy changes(state.data(), &AccountState::isConnectedChanged);
        QVERIFY(QMetaObject::invokeMethod(state.data(), "slotCheckConnection"));
        QCOMPARE(changes.size(), 0);
        QVERIFY(state->isConnected());
    }

    void quotaRefreshWaitsAfterUnconfirmedUserChange()
    {
        ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example"_s));
        account->setDavUser(u"alice"_s);
        account->setFileProviderDomainIdentifier(u"registered-domain"_s);
        const auto network = new FakeQNAM({});
        account->setCredentials(new FileProviderTestCredentials(network));
        FakeAccountState state(account);
        UserInfo quota(&state, false, false);
        QList<QUrl> requests;
        network->setOverride([&](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            requests.append(request.url());
            const auto body = R"({"ocs":{"meta":{"statuscode":100},"data":{"id":"migrated-id"}}})";
            return new FakeJsonReply(operation, request, network, 200, QJsonDocument::fromJson(body));
        });
        QSignalSpy finished(network, &QNetworkAccessManager::finished);
        quota.setActive(true);
        QTRY_COMPARE(finished.size(), 1);
        QCOMPARE(requests.size(), 1);
        QCOMPARE(requests.first().path(), u"/ocs/v1.php/cloud/user"_s);
        QCOMPARE(account->davUser(), u"alice"_s);

        // The connection check completed without confirming the new DAV root.
        state.setStateForTesting(AccountState::Disconnected);
        state.setStateForTesting(AccountState::Connected);
        QCOMPARE(requests.size(), 1);
    }

    void validatesFileProviderDavUser_data()
    {
        QTest::addColumn<QString>("reportedUser");
        QTest::addColumn<DavResponse>("response");
        QTest::addColumn<bool>("moved");
        QTest::addColumn<bool>("confirmed");

        QTest::newRow("backend ID changed") << u"migrated-id"_s << DavResponse::Success << false << true;
        QTest::newRow("escaped apostrophe in DAV root") << u"dav-qa'o"_s << DavResponse::Success << false << true;
        QTest::newRow("server URL and backend ID changed") << u"migrated-id"_s << DavResponse::Success << true << true;
        QTest::newRow("same-origin DAV redirect") << u"alice"_s << DavResponse::Redirect << false << true;
        QTest::newRow("new server URL") << u"alice"_s << DavResponse::Success << true << true;
        QTest::newRow("failed property") << u"migrated-id"_s << DavResponse::FailedProperty << false << false;
        QTest::newRow("malformed HTTP version") << u"migrated-id"_s << DavResponse::MalformedStatus << false << false;
        QTest::newRow("conflicting property statuses") << u"migrated-id"_s << DavResponse::ConflictingStatuses << false << false;
        QTest::newRow("conflicting propstat blocks") << u"migrated-id"_s << DavResponse::ConflictingProperties << false << false;
        QTest::newRow("failed resource with successful property") << u"migrated-id"_s << DavResponse::FailedResource << false << false;
        QTest::newRow("previous root") << u"migrated-id"_s << DavResponse::OtherRoot << false << false;
        QTest::newRow("same path on another server") << u"migrated-id"_s << DavResponse::OtherOrigin << false << false;
        QTest::newRow("unrequested property") << u"migrated-id"_s << DavResponse::OtherProperty << false << false;
        QTest::newRow("ambiguous root") << u"migrated-id"_s << DavResponse::MultipleResponses << false << false;
        QTest::newRow("empty DAV response") << u"migrated-id"_s << DavResponse::Empty << true << false;
        QTest::newRow("missing DAV root") << u"migrated-id"_s << DavResponse::Missing << false << false;
        QTest::newRow("no authenticated ID") << QString{} << DavResponse::Success << true << false;
        QTest::newRow("invalid ID") << u"../alice"_s << DavResponse::Success << false << false;
        QTest::newRow("URL changed during check") << u"migrated-id"_s << DavResponse::Stale << false << false;
#ifndef TOKEN_AUTH_ONLY
        QTest::newRow("URL changed during encryption") << u"alice"_s << DavResponse::MovedDuringEncryption << true << false;
#endif
    }

    void validatesFileProviderDavUser()
    {
        QFETCH(QString, reportedUser);
        QFETCH(DavResponse, response);
        QFETCH(bool, moved);
        QFETCH(bool, confirmed);

        ConfigFile().setMacFileProviderModeEnabled(true);
        const auto disableMode = qScopeGuard([] {
            ConfigFile().setMacFileProviderModeEnabled(false);
        });
        const auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example/nextcloud"_s));
        account->setDavUser(u"alice"_s);
        account->setFileProviderDomainIdentifier(u"registered-domain"_s);
        const auto qnam = new FakeQNAM({});
        account->setCredentials(new FileProviderTestCredentials(qnam));
        const auto state = AccountStatePtr(new FakeAccountState(account));
        const auto expectedUser = reportedUser.isEmpty() || reportedUser == u"../alice"_s ? account->davUser() : reportedUser;
        const auto serverUrl = moved ? QUrl(u"https://moved.example/nextcloud"_s) : account->url();
        auto expectedRoot = account->davUrlForUser(expectedUser);
        expectedRoot.setHost(serverUrl.host());
        auto redirectedRoot = expectedRoot;
        redirectedRoot.setPath(expectedRoot.path() + u"canonical/"_s);
        auto userRequests = 0;
        auto davRequests = QList<QUrl>{};
        qnam->setOverride([&](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            const auto path = request.url().path();
            if (path == u"/nextcloud/ocs/v1.php/cloud/user"_s) {
                ++userRequests;
                const auto body = uR"({"ocs":{"meta":{"statuscode":100},"data":{"id":"%1"}}})"_s.arg(reportedUser);
                return new FakeJsonReply(operation, request, qnam, 200, QJsonDocument::fromJson(body.toUtf8()));
            }
            if (request.rawHeader("Depth") == "0") {
                davRequests.append(request.url());
                if (response == DavResponse::Stale) {
                    account->setUrl(QUrl(u"https://cloud.example/moved-again"_s));
                }
                if (response == DavResponse::Missing) {
                    return new FakeErrorReply(operation, request, qnam, 404);
                }
                if (response == DavResponse::Redirect && request.url() == expectedRoot) {
                    const auto reply = new FakeErrorReply(operation, request, qnam, 308);
                    reply->setError(QNetworkReply::NoError, {});
                    reply->setAttribute(QNetworkRequest::RedirectionTargetAttribute, redirectedRoot);
                    return reply;
                }
                if (response == DavResponse::Empty) {
                    return new FakePropfindReply(R"(<d:multistatus xmlns:d="DAV:"/>)", operation, request, qnam);
                }
                auto href = path;
                href.replace(u"'"_s, u"%27"_s);
                if (response == DavResponse::OtherRoot) {
                    href = account->davUrlForUser(account->davUser()).path();
                } else if (response == DavResponse::OtherOrigin) {
                    href.prepend(u"https://other.example"_s);
                }
                const auto status = response == DavResponse::FailedProperty ? u"403 Forbidden"_s : u"200 OK"_s;
                const auto property = response == DavResponse::OtherProperty ? u"getetag"_s : u"getlastmodified"_s;
                auto resource =
                    uR"(<d:response><d:href>%1</d:href>
                    <d:propstat><d:prop><d:%2>Mon, 01 Jun 2026 12:00:00 GMT</d:%2></d:prop>
                    <d:status>HTTP/1.1 %3</d:status></d:propstat></d:response>)"_s.arg(href, property, status);
                if (response == DavResponse::MalformedStatus) {
                    resource.replace(u"HTTP/1.1"_s, u"HTTP/xyz"_s);
                } else if (response == DavResponse::ConflictingStatuses) {
                    resource.replace(u"</d:propstat>"_s, u"<d:status>HTTP/1.1 403 Forbidden</d:status></d:propstat>"_s);
                } else if (response == DavResponse::ConflictingProperties) {
                    resource.replace(
                        u"</d:response>"_s,
                        u"<d:propstat><d:prop><d:getlastmodified/></d:prop><d:status>HTTP/1.1 403 Forbidden</d:status></d:propstat></d:response>"_s);
                } else if (response == DavResponse::FailedResource) {
                    resource.replace(u"</d:response>"_s, u"<d:status>HTTP/1.1 404 Not Found</d:status></d:response>"_s);
                } else if (response == DavResponse::MultipleResponses) {
                    resource += u"<d:response><d:href>/another/</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>"_s;
                }
                const auto xml = uR"(<d:multistatus xmlns:d="DAV:">%1</d:multistatus>)"_s.arg(resource);
                return new FakePropfindReply(xml.toUtf8(), operation, request, qnam);
            }
            return new FakeJsonReply(operation, request, qnam, 200, QJsonDocument::fromJson("{}"));
        });

        const auto validator = QPointer(new ConnectionValidator(state, {}));
        const auto rootValidated = QSignalSpy(state.data(), &AccountState::fileProviderBindingValidated);
        const auto connectionResult = QSignalSpy(validator, &ConnectionValidator::connectionResult);
#ifndef TOKEN_AUTH_ONLY
        // Observe the ID used by encryption before the validator handles initializationFinished.
        QString encryptionUser;
        connect(account->e2e(), &ClientSideEncryption::initializationFinished, validator.data(), [&] {
            encryptionUser = account->davUser();
            QCOMPARE(rootValidated.size(), 0);
            if (response == DavResponse::MovedDuringEncryption) {
                account->setUrl(QUrl(u"https://cloud.example/moved-again"_s));
            }
        });
#endif
        ConnectionValidatorTestAccess::checkAfterServerDiscovery(*state, *validator, serverUrl);
        QCOMPARE(rootValidated.size(), 0);
        QCOMPARE(account->davUser(), u"alice"_s);
        QTRY_VERIFY(validator.isNull());
        QCOMPARE(userRequests, 1);
        QCOMPARE(davRequests.size(), response == DavResponse::Redirect ? 2 : 1);
        QCOMPARE(davRequests.first(), expectedRoot);
        if (response == DavResponse::Redirect) {
            QCOMPARE(davRequests.last(), redirectedRoot);
        }
        QCOMPARE(connectionResult.size(), 1);
        const auto status = connectionResult.first().first().value<ConnectionValidator::Status>();
        QCOMPARE(status == ConnectionValidator::Connected, response != DavResponse::Missing);
#ifndef TOKEN_AUTH_ONLY
        if (confirmed) {
            QCOMPARE(encryptionUser, reportedUser);
        }
#endif
        QCOMPARE(rootValidated.size(), confirmed ? 1 : 0);
        QCOMPARE(account->davUser(), confirmed ? reportedUser : u"alice"_s);
        QCOMPARE(account->fileProviderDomainNeedsReset(), response == DavResponse::Stale || moved || (confirmed && reportedUser != u"alice"_s));
    }
#endif

    void capabilitiesRevalidation()
    {
        const auto account = createAccount();
        const auto initialTag = R"("initial")"_ba;
        const auto updatedTag = R"("updated")"_ba;

        validate(account, {}, sharingEnabled, initialTag);
        verifyInitialCapabilities(account);

        const QSignalSpy changes(account.data(), &Account::capabilitiesChanged);
        validate(account, initialTag, {});
        QCOMPARE(changes.count(), 0);
        verifyInitialCapabilities(account);

        validate(account, initialTag, sharingDisabled, updatedTag);
        QVERIFY(!account->capabilities().shareAPI());
        QCOMPARE(account->serverVersion(), u"29.0.0"_s);

        validate(account, updatedTag, sharingEnabled);
        QVERIFY(account->capabilities().shareAPI());
        QCOMPARE(account->capabilities().etag(), QByteArray{});
        validate(account, {}, sharingDisabled);
        QVERIFY(!account->capabilities().shareAPI());
    }

    void failedResponseDoesNotReusePreviousTag()
    {
        const auto account = createAccount();
        const auto tag = R"("valid")"_ba;
        validate(account, {}, sharingEnabled, tag);
        const auto error = R"({"ocs":{"meta":{"statuscode":500},"data":{"capabilities":{"core":{}}}}})";
        validate(account, tag, error, R"("error")"_ba);
        QVERIFY(account->capabilities().etag().isEmpty());
    }

    void invalidCapabilitiesDoNotSupplyAnEtag()
    {
        const auto account = createAccount();
        validate(account, {}, R"({"ocs":{"meta":{"statuscode":100},"data":{}}})", R"("invalid")"_ba);
        QVERIFY(!account->capabilities().isValid());
        QVERIFY(account->capabilities().etag().isEmpty());
        validate(account, {}, sharingEnabled);
        QVERIFY(account->capabilities().isValid());
    }

    void retriesMissingEditorsOnNotModified()
    {
        const auto account = createAccount();
        const auto tag = R"("editors")"_ba;
        const auto body = R"({"ocs":{"meta":{"statuscode":100},"data":{"capabilities":{
            "files":{"directEditing":{"url":"https://cloud.example/edit","etag":"list"}}
        }}}})";
        const auto type = QMimeDatabase().mimeTypeForName(u"text/plain"_s);
        const auto hasEditor = [&] {
            auto caps = account->capabilities();
            return caps.getDirectEditorForMimetype(type) != nullptr;
        };

        validate(account, {}, body, tag);
        QCOMPARE(_editorRequests, 1);
        QVERIFY(!hasEditor());

        validate(account, tag, {});
        QCOMPARE(_editorRequests, 2);
        QVERIFY(QTest::qWaitFor(hasEditor));

        validate(account, tag, {});
        QCOMPARE(_editorRequests, 2);
        QVERIFY(hasEditor());
    }

private:
    int _editorRequests = 0;

    static constexpr auto sharingEnabled = R"({"ocs":{"meta":{"statuscode":100},"data":{"capabilities":{
        "core":{"status":{"version":"28.0.0"}},"files_sharing":{"api_enabled":true}
    }}}})";
    static constexpr auto sharingDisabled = R"({"ocs":{"meta":{"statuscode":100},"data":{"capabilities":{
        "core":{"status":{"version":"29.0.0"}},"files_sharing":{"api_enabled":false}
    }}}})";

    static void verifyInitialCapabilities(const AccountPtr &account)
    {
        QVERIFY(account->capabilities().shareAPI());
        QCOMPARE(account->serverVersion(), u"28.0.0"_s);
    }

    static AccountPtr createAccount()
    {
        const auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example/owncloud"_s));
        account->setCredentials(new FakeCredentials(new FakeQNAM({})));
        return account;
    }

    QNetworkReply *validationReply(FakeQNAM *manager, QNetworkAccessManager::Operation operation, const QNetworkRequest &request)
    {
        const auto path = request.url().path();
        if (path.endsWith(u"/directEditing"_s)) {
            ++_editorRequests;
            if (_editorRequests == 1) {
                constexpr auto serviceUnavailable = 503;
                return new FakeErrorReply(operation, request, manager, serviceUnavailable);
            }
            const auto editors = R"({"ocs":{"meta":{"statuscode":200},"data":{"editors":{
                "text":{"id":"text","name":"Text","mimetypes":["text/plain"]}
            }}}})";
            return new FakePayloadReply(operation, request, editors, manager);
        }
        if (path.endsWith(u"/status.php"_s)) {
            return new FakePayloadReply(operation, request, R"({"installed":true})", manager);
        }
        if (path.endsWith(u"/terms_of_service/terms"_s)) {
            return new FakePayloadReply(operation, request, R"({"ocs":{"data":{"hasSigned":false}}})", manager);
        }
        if (operation == QNetworkAccessManager::CustomOperation) {
            return nullptr;
        }
        return new FakePayloadReply(operation, request, "{}", manager);
    }

    void validate(const AccountPtr &account, const QByteArray &expectedTag, const QByteArray &body, const QByteArray &responseTag = {})
    {
        constexpr auto notModified = 304;
        const auto manager = dynamic_cast<FakeQNAM *>(account->networkAccessManager());
        QVERIFY(manager);
        auto requests = QList<QNetworkRequest>{};
        manager->setOverride([&](auto operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.url().path().endsWith(u"/cloud/capabilities"_s)) {
                requests.append(request);
                if (body.isEmpty()) {
                    return new FakeJsonReply(operation, request, manager, notModified);
                }
                const auto reply = new FakePayloadReply(operation, request, body, manager);
                if (!responseTag.isEmpty()) {
                    reply->_additionalHeaders.insert(QNetworkRequest::ETagHeader, responseTag);
                }
                return reply;
            }
            return validationReply(manager, operation, request);
        });

        const auto validator = new ConnectionValidator(AccountStatePtr(new FakeAccountState(account)), {});
        QSignalSpy result(validator, &ConnectionValidator::connectionResult);
        validator->checkServerAndAuth();
        const auto finished = result.wait();
        manager->setOverride({});
        QVERIFY(finished);
        QCOMPARE(result.first().first().value<ConnectionValidator::Status>(), ConnectionValidator::NeedToSignTermsOfService);
        verifyCapabilitiesRequest(requests, expectedTag);
    }

    static void verifyCapabilitiesRequest(const QList<QNetworkRequest> &requests, const QByteArray &expectedTag)
    {
        QCOMPARE(requests.size(), 1);
        QCOMPARE(requests.first().hasRawHeader("If-None-Match"), !expectedTag.isEmpty());
        QCOMPARE(requests.first().rawHeader("If-None-Match"), expectedTag);
    }
};

QTEST_MAIN(TestConnectionValidator)
#include "testconnectionvalidator.moc"
