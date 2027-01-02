/*
 * SPDX-FileCopyrightText: 2027 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "gui/connectionvalidator.h"
#include "syncenginetestutils.h"
#include "testhelper.h"

#include <QMimeDatabase>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestCapabilitiesRevalidation : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
    }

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

QTEST_MAIN(TestCapabilitiesRevalidation)
#include "testcapabilitiesrevalidation.moc"
