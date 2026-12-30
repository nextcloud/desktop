/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QMetaMethod>
#include <QNetworkProxy>
#include <QPointer>
#include <QRegularExpression>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTest>
#include <QUrlQuery>

#include <algorithm>
#include <array>
#include <memory>
#include <vector>

#include "creds/webflowcredentials.h"
#include "gui/sharing/addrecipientjob.h"
#include "gui/sharing/addsourcejob.h"
#include "gui/sharing/createsharejob.h"
#include "gui/sharing/deletesharejob.h"
#include "gui/sharing/generatesecretjob.h"
#include "gui/sharing/getsharejob.h"
#include "gui/sharing/getsharesjob.h"
#include "gui/sharing/permissionmodel.h"
#include "gui/sharing/property.h"
#include "gui/sharing/propertymodel.h"
#include "gui/sharing/recipientmodel.h"
#include "gui/sharing/recipientsearchmodel.h"
#include "gui/sharing/removerecipientjob.h"
#include "gui/sharing/removesourcejob.h"
#include "gui/sharing/searchrecipientsjob.h"
#include "gui/sharing/setpermissionjob.h"
#include "gui/sharing/setpermissionpresetjob.h"
#include "gui/sharing/setpropertyjob.h"
#include "gui/sharing/setrecipientpermissionjob.h"
#include "gui/sharing/setrecipientsecretjob.h"
#include "gui/sharing/setsharestatejob.h"
#include "gui/sharing/sharingconstants.h"
#include "gui/sharing/sharingcontroller.h"
#include "gui/sharing/unifiedshare.h"
#include "gui/sharing/unifiedsharelistmodel.h"
#include "gui/sharing/unifiedsharingrequest.h"
#include "gui/sharing/updatesharejob.h"
#include "httplogger.h"
#include "syncenginetestutils.h"

using namespace OCC;
using namespace OCC::Gui::Sharing;
using namespace Qt::StringLiterals;

class TestUnifiedSharing : public QObject
{
    Q_OBJECT

private:
    static QVariantMap sharingCapabilities(bool publicLinks, bool email = true)
    {
        const auto filesSharing = QVariantMap{
            {u"api_enabled"_s, true},
            {u"public"_s, QVariantMap{{u"enabled"_s, publicLinks}}},
            {u"sharebymail"_s, QVariantMap{{u"enabled"_s, email}}},
        };
        return {{u"files_sharing"_s, filesSharing}};
    }

  private Q_SLOTS:
      void typedJobSignalsExposeJsonMetatypes()
      {
          const auto jsonType = QMetaType::fromType<QJsonDocument>();
          QVERIFY(jsonType.isValid());

          const auto shareCreated = QMetaMethod::fromSignal(&CreateShareJob::shareCreated);
          const auto sharesFetched = QMetaMethod::fromSignal(&GetSharesJob::sharesFetched);
          const auto shareUpdated = QMetaMethod::fromSignal(&UpdateShareJob::shareUpdated);

          QCOMPARE(shareCreated.parameterMetaType(0).id(), jsonType.id());
          QCOMPARE(sharesFetched.parameterMetaType(0).id(), jsonType.id());
          QCOMPARE(shareUpdated.parameterMetaType(0).id(), jsonType.id());
      }

    void recipientsPreserveServerIdentityAndCapabilities()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto share = Share::fromJson(
            QJsonDocument{QJsonObject{
                {"ocs"_L1,
                 QJsonObject{
                     {"data"_L1,
                      QJsonObject{
                          {"id"_L1, "share-1"_L1},
                          {"recipients"_L1,
                           QJsonArray{QJsonObject{
                                          {"class"_L1, "federated-user"_L1},
                                          {"display_name"_L1, "Alice"_L1},
                                          {"value"_L1, "alice"_L1},
                                          {"instance"_L1, "cloud.example.com"_L1},
                                          {"icon"_L1,
                                           QJsonObject{
                                               {"svg"_L1, "<svg/>"_L1},
                                               {"light"_L1, "https://cloud.example.com/light.svg"_L1},
                                               {"dark"_L1, "https://cloud.example.com/dark.svg"_L1},
                                           }},
                                          {"secret"_L1,
                                           QJsonObject{
                                               {"updatable"_L1, true},
                                               {"value"_L1, "public-secret"_L1},
                                               {"url"_L1, "https://cloud.example.com/s/public-secret"_L1},
                                           }},
                                          {"initiator"_L1, QJsonObject{{"display_name"_L1, "Bob"_L1}}},
                                          {"permissions"_L1,
                                           QJsonArray{QJsonObject{{"class"_L1, "view"_L1}, {"display_name"_L1, "View files"_L1}, {"enabled"_L1, true}}}},
                                      },
                                      QJsonObject{
                                          {"class"_L1, "user"_L1},
                                          {"display_name"_L1, "Carol"_L1},
                                          {"value"_L1, "carol"_L1},
                                          {"secret"_L1, QJsonObject{{"updatable"_L1, false}}},
                                      }}},
                      }},
                 }},
            }},
            fakeFolder.account());

        QCOMPARE(share->recipients().size(), 2);
        const auto recipient = share->recipients().constFirst();
        QCOMPARE(recipient->className(), "federated-user"_L1);
        QCOMPARE(recipient->value(), "alice"_L1);
        QCOMPARE(recipient->instance(), std::optional<QString>{"cloud.example.com"_L1});
        QCOMPARE(recipient->instanceString(), "cloud.example.com"_L1);
        QCOMPARE(recipient->iconSvg(), "<svg/>"_L1);
        QCOMPARE(recipient->iconLight(), "https://cloud.example.com/light.svg"_L1);
        QCOMPARE(recipient->iconDark(), "https://cloud.example.com/dark.svg"_L1);
        QVERIFY(recipient->secretUpdatable());
        QCOMPARE(recipient->secretValue(), std::optional<QString>{"public-secret"_L1});
        QCOMPARE(recipient->secretUrl(), std::optional<QString>{"https://cloud.example.com/s/public-secret"_L1});
        QCOMPARE(recipient->secretUrlString(), "https://cloud.example.com/s/public-secret"_L1);
        QCOMPARE(recipient->initiatorDisplayName(), "Bob"_L1);
        QCOMPARE(recipient->permissions().size(), 1);
        QCOMPARE(recipient->permissions().constFirst()->className(), "view"_L1);
        QVERIFY(recipient->permissions().constFirst()->enabled());

        RecipientModel model;
        model.setShare(share.get());
        QAbstractItemModelTester modelTester(&model);
        QCOMPARE(model.rowCount(), 2);
        const auto index = model.index(0);
        QCOMPARE(model.data(index, RecipientModel::InstanceRole).toString(), "cloud.example.com"_L1);
        QCOMPARE(model.data(index, RecipientModel::IconSvgUrlRole).toString(), "data:image/svg+xml;base64,PHN2Zy8+"_L1);
        QVERIFY(model.data(index, RecipientModel::SecretUpdatableRole).toBool());
        QCOMPARE(model.data(index, RecipientModel::SecretUrlRole).toString(), "https://cloud.example.com/s/public-secret"_L1);
        QCOMPARE(model.data(index, RecipientModel::InitiatorDisplayNameRole).toString(), "Bob"_L1);

        const auto recipientWithoutLinkIndex = model.index(1);
        const auto missingSecretUrl = model.data(recipientWithoutLinkIndex, RecipientModel::SecretUrlRole);
        QVERIFY(missingSecretUrl.isValid());
        QCOMPARE(missingSecretUrl.toString(), QString{});

        PermissionModel permissionModel;
        permissionModel.setRecipient(recipient);
        QAbstractItemModelTester permissionModelTester{&permissionModel};
        QCOMPARE(permissionModel.rowCount(), 1);
        QCOMPARE(permissionModel.data(permissionModel.index(0), PermissionModel::LabelRole).toString(), "View files"_L1);
    }

    void recipientPermissionModelUsesSharePermissionsWhenRecipientDataIsMissing()
    {
        const auto share = Share::fromJson(QJsonDocument{QJsonObject{
                                               {"ocs"_L1,
                                                QJsonObject{
                                                    {"data"_L1,
                                                     QJsonObject{
                                                         {"permissions"_L1,
                                                          QJsonArray{QJsonObject{
                                                              {"class"_L1, "view"_L1},
                                                              {"display_name"_L1, "View files"_L1},
                                                              {"enabled"_L1, true},
                                                          }}},
                                                         {"recipients"_L1,
                                                          QJsonArray{QJsonObject{
                                                              {"class"_L1, "OC\\Core\\Sharing\\Recipient\\UserShareRecipientType"_L1},
                                                              {"display_name"_L1, "Alice"_L1},
                                                              {"value"_L1, "alice"_L1},
                                                          }}},
                                                     }},
                                                }},
                                           }},
                                           {});
        QVERIFY(share);

        PermissionModel model;
        model.setShare(share.get());
        model.setRecipient(share->recipients().constFirst());
        QAbstractItemModelTester modelTester{&model};

        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(model.data(model.index(0), PermissionModel::LabelRole).toString(), "View files"_L1);
        QVERIFY(model.data(model.index(0), PermissionModel::EnabledRole).toBool());

        share->recipients().constFirst()->setPermissionOverride("view"_L1, false);
        QVERIFY(!model.data(model.index(0), PermissionModel::EnabledRole).toBool());
    }

    void recipientPermissionModelUsesSharePermissionsWhenRecipientPermissionsAreEmpty()
    {
        const auto share = Share::fromJson(QJsonDocument{QJsonObject{
                                               {"ocs"_L1,
                                                QJsonObject{
                                                    {"data"_L1,
                                                     QJsonObject{
                                                         {"permissions"_L1,
                                                          QJsonArray{QJsonObject{
                                                              {"class"_L1, "view"_L1},
                                                              {"display_name"_L1, "View files"_L1},
                                                              {"enabled"_L1, true},
                                                          }}},
                                                         {"recipients"_L1,
                                                          QJsonArray{QJsonObject{
                                                              {"class"_L1, "OC\\Core\\Sharing\\Recipient\\UserShareRecipientType"_L1},
                                                              {"display_name"_L1, "Alice"_L1},
                                                              {"value"_L1, "alice"_L1},
                                                              {"permissions"_L1, QJsonArray{}},
                                                          }}},
                                                     }},
                                                }},
                                           }},
                                           {});
        QVERIFY(share);

        PermissionModel model;
        model.setShare(share.get());
        model.setRecipient(share->recipients().constFirst());
        QAbstractItemModelTester modelTester{&model};

        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(model.data(model.index(0), PermissionModel::LabelRole).toString(), "View files"_L1);
        QVERIFY(model.data(model.index(0), PermissionModel::EnabledRole).toBool());
    }

    void recipientPermissionModelKeepsSharePermissionsWhenRecipientOverridesOnePermission()
    {
        const auto share =
            Share::fromJson(QJsonDocument{QJsonObject{
                                {"ocs"_L1,
                                 QJsonObject{
                                     {"data"_L1,
                                      QJsonObject{
                                          {"permissions"_L1,
                                           QJsonArray{
                                               QJsonObject{{"class"_L1, "view"_L1}, {"display_name"_L1, "View files"_L1}, {"enabled"_L1, true}},
                                               QJsonObject{{"class"_L1, "download"_L1}, {"display_name"_L1, "Download files"_L1}, {"enabled"_L1, true}},
                                           }},
                                          {"recipients"_L1,
                                           QJsonArray{QJsonObject{
                                               {"class"_L1, "OC\\Core\\Sharing\\Recipient\\UserShareRecipientType"_L1},
                                               {"display_name"_L1, "Alice"_L1},
                                               {"value"_L1, "alice"_L1},
                                               {"permissions"_L1,
                                                QJsonArray{QJsonObject{
                                                    {"class"_L1, "download"_L1},
                                                    {"display_name"_L1, "Download files"_L1},
                                                    {"enabled"_L1, false},
                                                }}},
                                           }}},
                                      }},
                                 }},
                            }},
                            {});
        QVERIFY(share);

        PermissionModel model;
        model.setShare(share.get());
        model.setRecipient(share->recipients().constFirst());
        QAbstractItemModelTester modelTester{&model};

        QCOMPARE(model.rowCount(), 2);
        QCOMPARE(model.data(model.index(0), PermissionModel::LabelRole).toString(), "View files"_L1);
        QVERIFY(model.data(model.index(0), PermissionModel::EnabledRole).toBool());
        QCOMPARE(model.data(model.index(1), PermissionModel::LabelRole).toString(), "Download files"_L1);
        QVERIFY(!model.data(model.index(1), PermissionModel::EnabledRole).toBool());
    }

    void sharePropertiesPreserveServerMetadataAndUseTypedFields()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto share = Share::fromJson(QJsonDocument::fromJson(R"json({
                "ocs": {
                    "data": {
                        "id": "share-1",
                        "properties": [{
                            "class": "later-string",
                            "display_name": "Description",
                            "hint": "Add a description",
                            "priority": 20,
                            "required": true,
                            "advanced": false,
                            "type": "string",
                            "min_length": 3,
                            "max_length": 40,
                            "value": "Hello"
                        }, {
                            "class": "first-enum",
                            "display_name": "Visibility",
                            "hint": null,
                            "priority": 10,
                            "required": false,
                            "advanced": true,
                            "type": "enum",
                            "valid_values": ["private", "public"],
                            "value": "private"
                        }, {
                            "class": "expiry",
                            "display_name": "Expiration date",
                            "hint": null,
                            "priority": 30,
                            "required": false,
                            "advanced": false,
                            "type": "date",
                            "min_date": "2026-07-30T00:00:00+00:00",
                            "max_date": "2026-08-30T00:00:00+00:00",
                            "value": null
                        }, {
                            "class": "protected",
                            "display_name": "Password",
                            "hint": null,
                            "priority": 40,
                            "required": false,
                            "advanced": false,
                            "type": "password",
                            "value": null
                        }, {
                            "class": "notify",
                            "display_name": "Notify",
                            "hint": null,
                            "priority": 50,
                            "required": false,
                            "advanced": false,
                            "type": "boolean",
                            "value": "true"
                        }]
                    }
                }
            })json"),
                                     fakeFolder.account());

        PropertyModel model;
        model.setShare(share.get());
        QAbstractItemModelTester modelTester(&model);

        QCOMPARE(model.rowCount(), 4);
        QVERIFY(!model.data({}, PropertyModel::LabelRole).isValid());
        const auto stringIndex = model.index(3);
        QCOMPARE(model.data(stringIndex, PropertyModel::TypeRole).toInt(), static_cast<int>(PropertyModel::String));
        QCOMPARE(model.data(stringIndex, PropertyModel::RequiredRole).toBool(), true);
        QCOMPARE(model.data(stringIndex, PropertyModel::MinimumRole).toInt(), 3);
        QCOMPARE(model.data(stringIndex, PropertyModel::MaximumRole).toInt(), 40);

        const auto dateIndex = model.index(2);
        QCOMPARE(model.data(dateIndex, PropertyModel::TypeRole).toInt(), static_cast<int>(PropertyModel::Date));
        QCOMPARE(model.data(dateIndex, PropertyModel::MinimumRole).toString(), "2026-07-30T00:00:00+00:00"_L1);
        QCOMPARE(model.data(dateIndex, PropertyModel::MaximumRole).toString(), "2026-08-30T00:00:00+00:00"_L1);
        QCOMPARE(model.data(model.index(1), PropertyModel::TypeRole).toInt(), static_cast<int>(PropertyModel::Password));
        QCOMPARE(model.data(model.index(0), PropertyModel::TypeRole).toInt(), static_cast<int>(PropertyModel::Boolean));

        model.setAdvanced(true);
        QCOMPARE(model.rowCount(), 1);
        const auto enumIndex = model.index(0);
        QCOMPARE(model.data(enumIndex, PropertyModel::PropertyRole).toString(), "first-enum"_L1);
        QCOMPARE(model.data(enumIndex, PropertyModel::TypeRole).toInt(), static_cast<int>(PropertyModel::Enum));
        QCOMPARE(model.data(enumIndex, PropertyModel::AdvancedRole).toBool(), true);
        QCOMPARE(model.data(enumIndex, PropertyModel::ValidValuesRole).toStringList(), QStringList({"private"_L1, "public"_L1}));

    }

    void permissionModelIsReadOnlyAndTracksOnlyItsCurrentShare()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto shareWithOnePermission = Share::fromJson(QJsonDocument::fromJson(R"json({
                "ocs": {"data": {
                    "id": "share-1",
                    "permissions": [{"class": "view", "display_name": "View files", "enabled": true}]
                }}
            })json"),
                                                      fakeFolder.account());
        auto shareWithTwoPermissions = Share::fromJson(QJsonDocument::fromJson(R"json({
                "ocs": {"data": {
                    "id": "share-2",
                    "permissions": [
                        {"class": "view", "display_name": "View files", "enabled": true},
                        {"class": "download", "display_name": "Download files", "enabled": false}
                    ]
                }}
            })json"),
                                                       fakeFolder.account());

        PermissionModel model;
        model.setShare(shareWithOnePermission.get());
        QAbstractItemModelTester modelTester(&model);
        QCOMPARE(model.rowCount(), 1);
        const auto index = model.index(0);
        QCOMPARE(model.data(index, PermissionModel::LabelRole).toString(), "View files"_L1);
        QVERIFY(!(model.flags(index) & Qt::ItemIsEditable));
        QVERIFY(!model.data(QModelIndex{}, PermissionModel::LabelRole).isValid());
        QCOMPARE(model.rowCount(model.index(0, 0)), 0);

        model.setShare(shareWithTwoPermissions.get());
        QCOMPARE(model.rowCount(), 2);
        shareWithOnePermission->updateFromJson(QJsonDocument::fromJson(R"json({
            "ocs": {"data": {"permissions": []}}
        })json"));
        QCOMPARE(model.rowCount(), 2);

    }

    void requestsAreConfiguredBeforeTheyStart()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        static thread_local auto traceLines = QStringList{};
        const auto previousHandler = qInstallMessageHandler([](QtMsgType, const QMessageLogContext &context, const QString &message) {
            if (qstrcmp(context.category, "sync.httplogger") == 0) {
                traceLines.append(message);
            }
        });
        const auto restoreLogHandler = qScopeGuard([previousHandler] {
            qInstallMessageHandler(previousHandler);
        });
        auto requestCount = 0;
        auto requestId = QByteArray{};
        auto requestPath = QString{};
        auto requestVerb = QByteArray{};
        auto requestQuery = QList<QPair<QString, QString>>{};
        auto requestBody = QJsonObject{};
        auto requestContentType = QByteArray{};

        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            ++requestCount;
            requestId = request.rawHeader("X-Request-ID");
            requestPath = request.url().path();
            requestQuery = QUrlQuery{request.url()}.queryItems();
            requestQuery.removeAll({"format"_L1, "json"_L1});
            std::ranges::sort(requestQuery);
            requestContentType = request.rawHeader("Content-Type");
            if (outgoingData) {
                if (!outgoingData->isOpen()) {
                    outgoingData->open(QIODevice::ReadOnly);
                }
                requestBody = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                outgoingData->reset();
            } else {
                requestBody = {};
            }
            requestVerb = request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (requestVerb.isEmpty()) {
                switch (operation) {
                case QNetworkAccessManager::GetOperation:
                    requestVerb = "GET";
                    break;
                case QNetworkAccessManager::PostOperation:
                    requestVerb = "POST";
                    break;
                case QNetworkAccessManager::PutOperation:
                    requestVerb = "PUT";
                    break;
                case QNetworkAccessManager::DeleteOperation:
                    requestVerb = "DELETE";
                    break;
                default:
                    break;
                }
            }

            auto statusCode = 200;
            if (requestVerb == "POST" && requestPath.endsWith("/api/v1/share"_L1)) {
                statusCode = 201;
            } else if (requestVerb == "DELETE" && requestPath.endsWith("/api/v1/share/share-1"_L1)) {
                statusCode = 204;
            }
            const auto response = QString{R"json({
                "ocs": {
                    "meta": {
                        "status": "ok",
                        "statuscode": %1,
                        "message": "OK"
                    },
                    "data": {
                        "id": "fixture-share-result"
                    }
                }
            })json"}
                                      .arg(statusCode)
                                      .toUtf8();
            return new FakePayloadReply{operation, request, response, this};
        });

        const auto secretMarker = "fixture-share-secret"_L1;
        const auto account = fakeFolder.account();
        auto share = Share::fromJson(QJsonDocument::fromJson(R"json({"ocs":{"data":{"id":"share-1"}}})json"), fakeFolder.account());

        const auto verifyRequest = [&](UnifiedSharingRequest *job,
                                       const QByteArray &expectedVerb,
                                       const QString &expectedPath,
                                       QList<QPair<QString, QString>> expectedQuery = {},
                                       const QJsonObject &expectedBody = {}) {
            traceLines.clear();
            QSignalSpy finishedSpy{job, &UnifiedSharingRequest::jobFinished};
            job->start();
            QVERIFY(finishedSpy.wait());
            QCOMPARE(requestVerb, expectedVerb);
            QVERIFY2(requestPath.endsWith(expectedPath), qPrintable(requestPath));
            std::ranges::sort(expectedQuery);
            QCOMPARE(requestQuery, expectedQuery);
            QCOMPARE(requestBody, expectedBody);
            if (!expectedBody.isEmpty()) {
                QCOMPARE(requestContentType, "application/json");
            }

            QVERIFY(!requestId.isEmpty());
            const auto traceId = QString::fromUtf8(requestId);
            for (const auto &line : traceLines) {
                QVERIFY(!line.contains("fixture-"_L1));
                QVERIFY(!line.contains(expectedPath));
            }
            QVERIFY(hasCorrelatedHttpTrace(traceLines, traceId, QString::fromUtf8(expectedVerb), 200));
        };

        verifyRequest(new SearchRecipientsJob{account, "ali"_L1, 10, 20, {"user-class"_L1, "group-class"_L1}, "share-1"_L1},
                      "GET",
                      "/ocs/v2.php/apps/sharing/api/v1/recipients",
                      {{"query"_L1, "ali"_L1},
                       {"offset"_L1, "10"_L1},
                       {"limit"_L1, "20"_L1},
                       {"filterRecipientTypeClasses%5B%5D"_L1, "user-class"_L1},
                       {"filterRecipientTypeClasses%5B%5D"_L1, "group-class"_L1},
                       {"id"_L1, "share-1"_L1}});
        verifyRequest(new GenerateSecretJob{account}, "GET", "/ocs/v2.php/apps/sharing/api/v1/secret");
        verifyRequest(new CreateShareJob{account}, "POST", "/ocs/v2.php/apps/sharing/api/v1/share");
        verifyRequest(new SetShareStateJob{account, share->id(), Share::State::Active},
                      "PUT",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/state",
                      {},
                      {{"state"_L1, "active"_L1}});
        verifyRequest(new AddSourceJob{account, share->id(), "42"_L1},
                      "POST",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/source",
                      {},
                      {{"class"_L1, SourceTypeClasses::node}, {"value"_L1, "42"_L1}});
        verifyRequest(new RemoveSourceJob{account, share->id(), "42"_L1},
                      "DELETE",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/source",
                      {{"class"_L1, SourceTypeClasses::node}, {"value"_L1, "42"_L1}});
        verifyRequest(new AddRecipientJob{account, share->id(), "recipient-class"_L1, "alice"_L1, "https://example.com"_L1},
                      "POST",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/recipient",
                      {},
                      {{"class"_L1, "recipient-class"_L1}, {"value"_L1, "alice"_L1}, {"instance"_L1, "https://example.com"_L1}});
        verifyRequest(new RemoveRecipientJob{account, share->id(), "recipient-class"_L1, "alice"_L1, "https://example.com"_L1},
                      "DELETE",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/recipient",
                      {{"class"_L1, "recipient-class"_L1}, {"value"_L1, "alice"_L1}, {"instance"_L1, "https%3A%2F%2Fexample.com"_L1}});
        verifyRequest(new SetRecipientSecretJob{account, share->id(), "recipient-class"_L1, "alice"_L1, secretMarker, "https://example.com"_L1},
                      "PUT",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/recipient/secret",
                      {},
                      {{"class"_L1, "recipient-class"_L1}, {"value"_L1, "alice"_L1}, {"secret"_L1, secretMarker}, {"instance"_L1, "https://example.com"_L1}});
        verifyRequest(new SetPropertyJob{account, share->id(), "property-class"_L1, std::nullopt},
                      "PUT",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/property",
                      {},
                      {{"class"_L1, "property-class"_L1}, {"value"_L1, QJsonValue::Null}});
        verifyRequest(new SetPermissionJob{account, share->id(), "permission-class"_L1, true},
                      "PUT",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/permission",
                      {},
                      {{"class"_L1, "permission-class"_L1}, {"enabled"_L1, true}});
        verifyRequest(new SetRecipientPermissionJob{account,
                                                    share->id(),
                                                    "recipient-class"_L1,
                                                    "alice"_L1,
                                                    std::optional<QString>{"https://example.com"_L1},
                                                    "permission-class"_L1,
                                                    false},
                      "PUT",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/recipient/permission",
                      {},
                      {{"recipientClass"_L1, "recipient-class"_L1},
                       {"recipientValue"_L1, "alice"_L1},
                       {"recipientInstance"_L1, "https://example.com"_L1},
                       {"permissionClass"_L1, "permission-class"_L1},
                       {"enabled"_L1, false}});
        verifyRequest(new SetPermissionPresetJob{account, share->id(), "preset-class"_L1},
                      "PUT",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/permission/preset",
                      {},
                      {{"permissionPresetClass"_L1, "preset-class"_L1}});
        verifyRequest(new DeleteShareJob{account, "share-1"_L1}, "DELETE", "/ocs/v2.php/apps/sharing/api/v1/share/share-1");
        verifyRequest(new GetShareJob{account, "share-1"_L1, secretMarker, QJsonObject{{"argument-class"_L1, QJsonObject{{"key"_L1, "value"_L1}}}}},
                      "POST",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1",
                      {},
                      {{"secret"_L1, secretMarker}, {"arguments"_L1, QJsonObject{{"argument-class"_L1, QJsonObject{{"key"_L1, "value"_L1}}}}}});
        verifyRequest(
            new GetSharesJob{account, "source-class"_L1, "42"_L1, "share-0"_L1, 50},
            "GET",
            "/ocs/v2.php/apps/sharing/api/v1/shares",
            {{"filterSourceTypeClass"_L1, "source-class"_L1}, {"filterSourceTypeValue"_L1, "42"_L1}, {"lastShareID"_L1, "share-0"_L1}, {"limit"_L1, "50"_L1}});
        verifyRequest(new AddRecipientJob{account, share->id(), "recipient-class"_L1, "alice"_L1},
                      "POST",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1/recipient",
                      {},
                      {{"class"_L1, "recipient-class"_L1}, {"value"_L1, "alice"_L1}});
        verifyRequest(new GetShareJob{account, "share-1"_L1}, "POST", "/ocs/v2.php/apps/sharing/api/v1/share/share-1");
        verifyRequest(new UnifiedSharingRequest{account, "/ocs/v2.php/apps/sharing/api/v1/share/share-1"_L1, "POST"_ba, {.parameters = {}, .passStatusCodes = {}, .body = QJsonObject{}}},
                      "POST",
                      "/ocs/v2.php/apps/sharing/api/v1/share/share-1");
        QCOMPARE(requestContentType, "application/json");
        verifyRequest(new GetSharesJob{account}, "GET", "/ocs/v2.php/apps/sharing/api/v1/shares", {{"limit"_L1, "100"_L1}});

        QCOMPARE(requestCount, 20);
    }

    void requestStartsOnlyOnce()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestCount = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requestCount;
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {
                        "status": "ok",
                        "statuscode": 200,
                        "message": "OK"
                    },
                    "data": {}
                }
            })json",
                                        this};
        });

        const auto job = new SearchRecipientsJob{fakeFolder.account(), "alice"_L1, 0, 10};
        QSignalSpy finishedSpy{job, &UnifiedSharingRequest::jobFinished};

        job->start();
        job->start();

        QVERIFY(finishedSpy.wait());
        QCOMPARE(requestCount, 1);
    }

    void partialShareUpdatesPreserveOmittedFields()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto share = Share::fromJson(QJsonDocument::fromJson(R"json({
                "ocs": {
                    "data": {
                        "id": "share-1",
                        "state": "draft",
                        "permission_preset": "view-preset",
                        "permissions": [{
                            "class": "view-permission",
                            "display_name": "View files",
                            "enabled": true
                        }],
                        "properties": [{
                            "class": "note-property",
                            "display_name": "Note to recipients",
                            "type": "string",
                            "value": "Hello"
                        }],
                        "recipients": [{
                            "class": "user-class",
                            "display_name": "Alice",
                            "value": "alice"
                        }]
                    }
                }
            })json"),
                                     fakeFolder.account());

        share->updateFromJson(QJsonDocument::fromJson(R"json({
            "ocs": {
                "data": {
                    "state": "active",
                    "recipients": [{
                        "class": "user-class",
                        "display_name": "Bob",
                        "value": "bob"
                    }]
                }
            }
        })json"));

        QCOMPARE(share->id(), "share-1"_L1);
        QCOMPARE(share->state(), Share::State::Active);
        QCOMPARE(share->permissionPreset(), "view-preset"_L1);
        QCOMPARE(share->permissions().size(), 1);
        QCOMPARE(share->properties().size(), 1);
        QCOMPARE(share->properties().constFirst()->displayName(), "Note to recipients"_L1);
        QCOMPARE(share->recipients().size(), 1);
        QCOMPARE(share->recipients().constFirst()->displayName(), "Bob"_L1);

        share->updateFromJson(QJsonDocument::fromJson(R"json({
            "ocs": {
                "data": {
                    "properties": []
                }
            }
        })json"));

        QVERIFY(share->properties().isEmpty());
        QCOMPARE(share->permissions().size(), 1);
        QCOMPARE(share->recipients().size(), 1);

        auto unknownShare = Share::fromJson(QJsonDocument::fromJson(R"json({
            "ocs": {"data": {"id": "unknown-share", "state": "paused"}}
        })json"),
                                            fakeFolder.account());
        QCOMPARE(unknownShare->state(), Share::State::Unknown);
    }

    void permissionPresetLabelsHideServerClassNames()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};

        const auto shareForPreset = [&](const QString &preset) {
            auto data = QJsonObject{};
            data.insert("permission_preset"_L1, preset);
            auto ocs = QJsonObject{};
            ocs.insert("data"_L1, data);
            auto root = QJsonObject{};
            root.insert("ocs"_L1, ocs);
            return Share::fromJson(QJsonDocument{root}, fakeFolder.account());
        };

        const auto viewShare = shareForPreset("OC\\Core\\Sharing\\Permission\\ViewSharePermissionPreset"_L1);
        QCOMPARE(viewShare->permissionPresetLabel(), "View only"_L1);

        const auto editShare = shareForPreset("OC\\Core\\Sharing\\Permission\\EditSharePermissionPreset"_L1);
        QCOMPARE(editShare->permissionPresetLabel(), "Can edit"_L1);

        const auto customShare = shareForPreset("custom-preset"_L1);
        QVERIFY(customShare->permissionPresetLabel().isEmpty());

        const auto unknownShare = shareForPreset({});
        QVERIFY(unknownShare->permissionPresetLabel().isEmpty());
    }

    void sharingControllerLoadsAllSharesWithoutCreatingOne()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestCount = 0;
        auto requestVerb = QByteArray{};
        auto requestQuery = QList<QPair<QString, QString>>{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requestCount;
            requestVerb = request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            requestQuery = QUrlQuery{request.url()}.queryItems();
            requestQuery.removeAll({"format"_L1, "json"_L1});
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {
                        "status": "ok",
                        "statuscode": 200,
                        "message": "OK"
                    },
                    "data": [
                        {"id": "share-1", "state": "active"},
                        {"id": "share-2", "state": "draft"}
                    ]
                }
            })json",
                                        this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        QSignalSpy sharesChangedSpy{&controller, &SharingController::sharesChanged};

        controller.initialize("42"_L1);

        QTRY_COMPARE(sharesChangedSpy.size(), 1);
        QCOMPARE(requestCount, 1);
        QCOMPARE(requestVerb, "GET");
        QCOMPARE(requestQuery,
                 (QList<QPair<QString, QString>>{
                     {"limit"_L1, "100"_L1},
                     {"filterSourceTypeClass"_L1, SourceTypeClasses::node},
                     {"filterSourceTypeValue"_L1, "42"_L1},
                 }));
        QCOMPARE(controller.shares().size(), 2);
        QCOMPARE(controller.shares().at(0)->id(), "share-1"_L1);
        QCOMPARE(controller.shares().at(1)->id(), "share-2"_L1);
    }

    void sharingControllerLoadsDetailsIntoSelectedShare()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto detailsRequests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            if (request.url().path().endsWith("/share/share-1"_L1)) {
                ++detailsRequests;
                return new FakePayloadReply{operation,
                                            request,
                                            R"json({
                "ocs": {
                    "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                    "data": {
                        "id": "share-1",
                        "state": "active",
                        "permission_preset": "",
                        "permissions": [{"class": "view", "display_name": "View files", "enabled": true}],
                        "properties": [{"class": "expiration", "display_name": "Expiration date", "type": "date", "advanced": true, "value": ""}]
                    }
                }
            })json",
                                            this};
            }

            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                    "data": [{"id": "share-1", "state": "active", "recipients": [{"class": "user", "display_name": "admin", "value": "admin"}]}]
                }
            })json",
                                        this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        const auto share = controller.shares().constFirst();

        PermissionModel permissionModel;
        permissionModel.setShare(share);
        PropertyModel propertyModel;
        propertyModel.setShare(share);
        propertyModel.setAdvanced(true);
        QCOMPARE(permissionModel.rowCount(), 0);
        QCOMPARE(propertyModel.rowCount(), 0);

        controller.fetchShareDetails(share);
        QTRY_COMPARE(detailsRequests, 1);
        QTRY_COMPARE(share->permissions().size(), 1);
        QCOMPARE(share->properties().size(), 1);
        QCOMPARE(share->properties().constFirst()->displayName(), "Expiration date"_L1);
        QTRY_COMPARE(permissionModel.rowCount(), 1);
        QTRY_COMPARE(propertyModel.rowCount(), 1);
        QCOMPARE(controller.shares().constFirst(), share);
    }

    void unifiedShareListModelExposesAllSharesInOneList()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                    "data": [{
                        "id": "external-share",
                        "state": "active",
                        "recipients": [{
                            "class": "OC\\Core\\Sharing\\Recipient\\EmailShareRecipientType",
                            "display_name": "alice@example.com",
                            "value": "alice@example.com"
                        }]
                    }, {
                        "id": "internal-share",
                        "state": "active",
                        "recipients": [{
                            "class": "OC\\Core\\Sharing\\Recipient\\UserShareRecipientType",
                            "display_name": "Bob",
                            "value": "bob"
                        }]
                    }, {
                        "id": "additional-share",
                        "state": "active",
                        "recipients": [{
                            "class": "OCA\\Deck\\Sharing\\Recipient\\BoardShareRecipientType",
                            "display_name": "Board members",
                            "value": "board-1"
                        }]
                    }, {
                        "id": "unfinished-share",
                        "state": "draft",
                        "recipients": [{
                            "class": "OC\\Core\\Sharing\\Recipient\\UserShareRecipientType",
                            "value": "carol"
                        }]
                    }, {
                        "id": "empty-draft",
                        "state": "draft"
                    }, {
                        "id": "deleted-share",
                        "state": "deleted"
                    }, {
                        "id": "unknown-share",
                        "state": "paused"
                    }]
                }
            })json",
                                        this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());

        UnifiedShareListModel model;
        model.setSharingController(&controller);
        QSignalSpy modelResetSpy{&model, &QAbstractItemModel::modelReset};

        controller.initialize("42"_L1);
        QAbstractItemModelTester modelTester(&model);

        QTRY_COMPARE(model.rowCount(), 7);
        QCOMPARE(model.data(model.index(0), UnifiedShareListModel::ItemTypeRole).value<UnifiedShareListModel::ItemType>(),
                 UnifiedShareListModel::ItemType::InternalLink);
        QCOMPARE(model.data(model.index(1), UnifiedShareListModel::ItemTypeRole).value<UnifiedShareListModel::ItemType>(),
                 UnifiedShareListModel::ItemType::CreatePublicLink);
        QCOMPARE(model.data(model.index(2), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "external-share"_L1);
        QCOMPARE(model.data(model.index(2), UnifiedShareListModel::RecipientNamesRole).toString(), "alice@example.com"_L1);
        QCOMPARE(model.data(model.index(3), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "internal-share"_L1);
        QCOMPARE(model.data(model.index(3), UnifiedShareListModel::RecipientNamesRole).toString(), "Bob"_L1);
        QCOMPARE(model.data(model.index(4), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "additional-share"_L1);
        QCOMPARE(model.data(model.index(5), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "unfinished-share"_L1);
        QCOMPARE(model.data(model.index(5), UnifiedShareListModel::RecipientNamesRole).toString(), "carol"_L1);
        QCOMPARE(model.data(model.index(6), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "empty-draft"_L1);
        QVERIFY(model.data(model.index(6), UnifiedShareListModel::RecipientNamesRole).toString().isEmpty());
        QCOMPARE(model.rowCount(model.index(0)), 0);
        QVERIFY(!model.data({}, UnifiedShareListModel::ShareRole).isValid());

        const auto internalShare = model.data(model.index(3), UnifiedShareListModel::ShareRole).value<Share *>();
        internalShare->updateFromJson(QJsonDocument::fromJson(R"json({
            "ocs": {"data": {"recipients": [{
                "class": "OC\\Core\\Sharing\\Recipient\\EmailShareRecipientType",
                "display_name": "bob@example.com",
                "value": "bob@example.com"
            }]}}
        })json"));

        QTRY_COMPARE(modelResetSpy.size(), 2);
        QCOMPARE(model.data(model.index(2), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "external-share"_L1);
        QCOMPARE(model.data(model.index(3), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "internal-share"_L1);

        const auto pendingShare = model.data(model.index(5), UnifiedShareListModel::ShareRole).value<Share *>();
        pendingShare->updateFromJson(QJsonDocument::fromJson(R"json({
            "ocs": {"data": {"state": "active"}}
        })json"));

        QTRY_COMPARE(modelResetSpy.size(), 3);
        QCOMPARE(model.data(model.index(2), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "external-share"_L1);
        QCOMPARE(model.data(model.index(3), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "internal-share"_L1);
        QCOMPARE(model.data(model.index(5), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "unfinished-share"_L1);
        QCOMPARE(model.data(model.index(6), UnifiedShareListModel::ShareRole).value<Share *>()->id(), "empty-draft"_L1);

        model.setSharingController(nullptr);
        QCOMPARE(model.rowCount(), 0);
    }

    void sharingControllerDestroysShareAndRemovesItFromTheList()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto destroyRequests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto deleting = request.url().path().endsWith("/api/v1/share/share-1"_L1);
            if (deleting) {
                ++destroyRequests;
            }

            const auto response = deleting ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 204, "message": "OK"},
                        "data": {}
                    }
                })json"}
                                           : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "active"}]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy sharesChangedSpy{&controller, &SharingController::sharesChanged};
        const auto share = controller.shares().constFirst();
        controller.destroyShare(share);
        controller.destroyShare(share);

        QTRY_VERIFY(controller.shares().isEmpty());
        QCOMPARE(destroyRequests, 1);
        QVERIFY(!controller.destroyingShare());
        QVERIFY(controller.shareDestructionError().isEmpty());
        QCOMPARE(sharesChangedSpy.size(), 1);
    }

    void sharingControllerReportsShareDestructionFailure()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto deleting = request.url().path().endsWith("/api/v1/share/share-1"_L1);
            const auto response = deleting ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "failure", "statuscode": 403, "message": "Not allowed"},
                        "data": {}
                    }
                })json"}
                                           : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "active"}]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy sharesChangedSpy{&controller, &SharingController::sharesChanged};
        const auto share = controller.shares().constFirst();
        controller.destroyShare(share);

        QTRY_COMPARE(controller.shareDestructionError(), "Not allowed"_L1);
        QVERIFY(!controller.destroyingShare());
        QCOMPARE(controller.shares().size(), 1);
        QVERIFY(sharesChangedSpy.isEmpty());
    }

    void sharingControllerCreatesDraftForSelectedRecipient()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestPaths = QStringList{};
        auto requestVerbs = QList<QByteArray>{};
        auto requestBodies = QList<QJsonObject>{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            const auto path = request.url().path();
            auto verb = request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb.isEmpty() && operation == QNetworkAccessManager::PostOperation) {
                verb = "POST";
            }
            requestPaths.append(path);
            requestVerbs.append(verb);

            auto body = QJsonObject{};
            if (outgoingData) {
                if (!outgoingData->isOpen()) {
                    outgoingData->open(QIODevice::ReadOnly);
                }
                body = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                outgoingData->reset();
            }
            requestBodies.append(body);

            const auto creating = path.endsWith("/api/v1/share"_L1);
            const auto addingRecipient = path.endsWith("/recipient"_L1);
            const auto response = QString{R"json({
                "ocs": {
                    "meta": {
                        "status": "ok",
                        "statuscode": %1,
                        "message": "OK"
                    },
                    "data": {
                        "id": "share-1",
                        "state": "draft",
                        "recipients": %2
                    }
                }
            })json"}
                                      .arg(creating ? 201 : 200)
                                      .arg(addingRecipient
                                               ? R"json([{"class":"user","display_name":"Alice","value":"alice","instance":"cloud.example.com"}])json"_L1
                                               : "[]"_L1)
                                      .toUtf8();
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        QSignalSpy sharesChangedSpy{&controller, &SharingController::sharesChanged};
        QSignalSpy creatingShareChangedSpy{&controller, &SharingController::creatingShareChanged};
        QSignalSpy shareCreatedSpy{&controller, &SharingController::shareCreated};

        controller.createShareForRecipient("42"_L1, "user"_L1, "alice"_L1, "cloud.example.com"_L1);

        QVERIFY(controller.creatingShare());
        controller.createShareForRecipient("42"_L1, "user"_L1, "alice"_L1, "cloud.example.com"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        QCOMPARE(sharesChangedSpy.size(), 1);
        QCOMPARE(shareCreatedSpy.size(), 1);
        QCOMPARE(shareCreatedSpy.constFirst().constFirst().value<Share *>(), controller.shares().constFirst());
        QCOMPARE(creatingShareChangedSpy.size(), 2);
        QVERIFY(!controller.creatingShare());
        QVERIFY(controller.shareCreationError().isEmpty());
        QCOMPARE(controller.shares().constFirst()->id(), "share-1"_L1);
        QCOMPARE(controller.shares().constFirst()->recipients().size(), 1);
        QCOMPARE(controller.shares().constFirst()->recipients().constFirst()->displayName(), "Alice"_L1);
        QCOMPARE(requestPaths.size(), 3);
        QVERIFY(requestPaths.at(0).endsWith("/api/v1/share"_L1));
        QVERIFY(requestPaths.at(1).endsWith("/api/v1/share/share-1/source"_L1));
        QVERIFY(requestPaths.at(2).endsWith("/api/v1/share/share-1/recipient"_L1));
        QCOMPARE(requestVerbs, (QList<QByteArray>{"POST", "POST", "POST"}));
        QCOMPARE(requestBodies.at(0), QJsonObject{});
        QCOMPARE(requestBodies.at(1), (QJsonObject{{"class"_L1, SourceTypeClasses::node}, {"value"_L1, "42"_L1}}));
        QCOMPARE(requestBodies.at(2),
                 (QJsonObject{{"class"_L1, "user"_L1}, {"value"_L1, "alice"_L1}, {"instance"_L1, "cloud.example.com"_L1}}));
    }

    void publicLinkActionFollowsAccountCapabilities()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        const auto account = fakeFolder.account();
        account->setCapabilities(sharingCapabilities(false));

        SharingController controller;
        UnifiedShareListModel model;
        model.setSharingController(&controller);
        controller.setAccount(account);

        using ItemType = UnifiedShareListModel::ItemType;
        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(model.index(0).data(UnifiedShareListModel::ItemTypeRole).value<ItemType>(), ItemType::InternalLink);

        account->setCapabilities(sharingCapabilities(true));
        QCOMPARE(model.rowCount(), 2);
        QCOMPARE(model.index(1).data(UnifiedShareListModel::ItemTypeRole).value<ItemType>(), ItemType::CreatePublicLink);

        account->setCapabilities({{u"files_sharing"_s, QVariantMap{{u"api_enabled"_s, false}}}});
        QCOMPARE(model.rowCount(), 1);
    }

    void disallowedRecipientsPreventShareCreation_data()
    {
        QTest::addColumn<QString>("recipientType");
        QTest::addColumn<QVariantMap>("capabilities");
        QTest::newRow("public link") << QString{} << sharingCapabilities(false);
        QTest::newRow("token recipient") << QString{RecipientTypeClasses::token} << sharingCapabilities(false);
        QTest::newRow("email recipient") << QString{RecipientTypeClasses::email} << sharingCapabilities(false);
        QTest::newRow("mail disabled") << QString{RecipientTypeClasses::email} << sharingCapabilities(true, false);
    }

    void disallowedRecipientsPreventShareCreation()
    {
        QFETCH(QString, recipientType);
        QFETCH(QVariantMap, capabilities);
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.account()->setCapabilities(capabilities);
        auto requests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requests;
            return new FakePayloadReply{operation, request, {}, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        if (recipientType.isEmpty()) {
            controller.createPublicLink("42"_L1);
        } else {
            controller.createShareForRecipient("42"_L1, recipientType, "alice@example.com"_L1);
        }

        QCOMPARE(requests, 0);
        QVERIFY(!controller.creatingShare());
    }

    void disablingPublicLinksWhileGeneratingSecretStopsCreation()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.account()->setCapabilities(sharingCapabilities(true));
        auto paths = QStringList{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            paths.append(request.url().path());
            const auto response = R"json({"ocs":{"meta":{"status":"ok","statuscode":200},"data":"public-secret"}})json"_ba;
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.createPublicLink("42"_L1);
        QVERIFY(controller.creatingShare());
        fakeFolder.account()->setCapabilities(sharingCapabilities(false));

        QTRY_VERIFY(!controller.creatingShare());
        QCOMPARE(paths.size(), 1);
        QVERIFY(paths.constFirst().endsWith("/api/v1/secret"_L1));
        QVERIFY(controller.shares().isEmpty());
    }

    void disabledPublicLinksPreventAddingEmailToExistingShare()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.account()->setCapabilities(sharingCapabilities(false));
        auto requests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requests;
            const auto response = R"json({"ocs":{"meta":{"status":"ok","statuscode":200},"data":[{"id":"share-1","state":"active"}]}})json"_ba;
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        controller.addRecipient(controller.shares().constFirst(), QString{RecipientTypeClasses::email}, "alice@example.com"_L1);
        QCOMPARE(requests, 1);
    }

    void disabledPublicLinksPreventActivatingPublicDraft()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.account()->setCapabilities(sharingCapabilities(false));
        auto paths = QStringList{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            paths.append(request.url().path());
            const auto response = R"json({
                "ocs": {
                    "meta": {"status":"ok","statuscode":200},
                    "data": [{
                        "id":"link","state":"draft",
                        "recipients":[{"class":"OC\\Core\\Sharing\\Recipient\\TokenShareRecipientType","value":"secret"}]
                    }]
                }
            })json"_ba;
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy failed{&controller, &SharingController::shareActivationFailed};
        controller.activateShare(controller.shares().constFirst());
        QCOMPARE(paths.size(), 1);
        QCOMPARE(failed.size(), 1);
    }

    void recipientSearchRespectsPublicLinkPolicy()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.account()->setCapabilities(sharingCapabilities(true));
        fakeFolder.setServerOverride([this](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto response = R"json({
                "ocs": {
                    "meta": {"status":"ok","statuscode":200},
                    "data": [
                        {"class":"OC\\Core\\Sharing\\Recipient\\EmailShareRecipientType","value":"alice@example.com"},
                        {"class":"OC\\Core\\Sharing\\Recipient\\UserShareRecipientType","value":"alice"}
                    ]
                }
            })json"_ba;
            return new FakePayloadReply{operation, request, response, this};
        });

        RecipientSearchModel model;
        model.setAccount(fakeFolder.account());
        model.setQuery("alice"_L1);
        QTRY_COMPARE(model.rowCount(), 2);

        fakeFolder.account()->setCapabilities(sharingCapabilities(false));
        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(model.index(0).data(RecipientSearchModel::TypeRole).toString(), RecipientTypeClasses::user);

        fakeFolder.account()->setCapabilities(sharingCapabilities(true));
        QCOMPARE(model.rowCount(), 2);
    }

    void sharingControllerCreatesAndActivatesPublicLink()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        const auto generatedRecipientValue = "abcdefghijklmnopqrstuvwxyz123456"_L1;
        const auto publicUrl = "https://example.com/s/public-secret"_L1;
        auto requestPaths = QStringList{};
        auto recipientBody = QJsonObject{};

        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            const auto path = request.url().path();
            requestPaths.append(path);

            if (path.endsWith("/api/v1/secret"_L1)) {
                return new FakePayloadReply{operation,
                                            request,
                                            QString{R"json({
                        "ocs": {
                            "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                            "data": "%1"
                        }
                    })json"}
                                                .arg(generatedRecipientValue)
                                                .toUtf8(),
                                            this};
            }

            if (path.endsWith("/recipient"_L1) && outgoingData) {
                if (!outgoingData->isOpen()) {
                    outgoingData->open(QIODevice::ReadOnly);
                }
                recipientBody = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                outgoingData->reset();
            }

            const auto creating = path.endsWith("/api/v1/share"_L1);
            const auto activating = path.endsWith("/state"_L1);
            const auto hasRecipient = path.endsWith("/recipient"_L1) || activating;
            const auto response = QString{R"json({
                "ocs": {
                    "meta": {"status": "ok", "statuscode": %1, "message": "OK"},
                    "data": {
                        "id": "public-share",
                        "state": "%2",
                        "permission_preset": "OC\\Core\\Sharing\\Permission\\ViewSharePermissionPreset",
                        "recipients": %3
                    }
                }
            })json"}
                                      .arg(creating ? 201 : 200)
                                      .arg(activating ? "active"_L1 : "draft"_L1)
                                      .arg(hasRecipient
                                               ? QString{R"json([{
                                                   "class": "OC\\Core\\Sharing\\Recipient\\TokenShareRecipientType",
                                                   "display_name": "Public link",
                                                   "value": "%1",
                                                   "secret": {"updatable": true, "url": "%2"}
                                               }])json"}
                                                     .arg(generatedRecipientValue, publicUrl)
                                               : "[]"_L1)
                                      .toUtf8();
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        QSignalSpy shareActivatedSpy{&controller, &SharingController::shareActivated};

        controller.createPublicLink("42"_L1);

        QTRY_COMPARE(shareActivatedSpy.size(), 1);
        QCOMPARE(controller.shares().size(), 1);
        const auto share = controller.shares().constFirst();
        QCOMPARE(share->state(), Share::State::Active);
        QVERIFY(share->isPublicLink());
        QCOMPARE(share->publicLinkUrl(), publicUrl);

        UnifiedShareListModel model;
        model.setSharingController(&controller);
        QAbstractItemModelTester modelTester(&model);
        QCOMPARE(model.rowCount(), 2);
        QCOMPARE(model.data(model.index(1), UnifiedShareListModel::PublicLinkRole).toBool(), true);
        QCOMPARE(model.data(model.index(1), UnifiedShareListModel::PublicLinkUrlRole).toString(), publicUrl);
        for (auto row = 0; row < model.rowCount(); ++row) {
            QVERIFY(model.data(model.index(row), UnifiedShareListModel::ItemTypeRole).value<UnifiedShareListModel::ItemType>()
                    != UnifiedShareListModel::ItemType::CreatePublicLink);
        }

        QCOMPARE(recipientBody,
                 (QJsonObject{{"class"_L1, RecipientTypeClasses::token}, {"value"_L1, generatedRecipientValue}}));
        QCOMPARE(requestPaths.size(), 5);
        QVERIFY(requestPaths.at(0).endsWith("/api/v1/secret"_L1));
        QVERIFY(requestPaths.at(1).endsWith("/api/v1/share"_L1));
        QVERIFY(requestPaths.at(2).endsWith("/api/v1/share/public-share/source"_L1));
        QVERIFY(requestPaths.at(3).endsWith("/api/v1/share/public-share/recipient"_L1));
        QVERIFY(requestPaths.at(4).endsWith("/api/v1/share/public-share/state"_L1));

        controller.createPublicLink("42"_L1);
        QCOMPARE(requestPaths.size(), 5);
    }

    void sharingControllerReportsPublicLinkSecretFailure()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestCount = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requestCount;
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": ""
                    }
                })json",
                                        this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());

        controller.createPublicLink("42"_L1);

        QTRY_VERIFY(!controller.shareCreationError().isEmpty());
        QCOMPARE(requestCount, 1);
        QVERIFY(controller.shares().isEmpty());
        QVERIFY(!controller.creatingShare());
    }

    void sharingControllerGeneratesInternalLinksWithoutNetwork()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.account()->setUrl(QUrl{u"https://example.com/nextcloud"_s});
        auto requestCount = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation, const QNetworkRequest &, QIODevice *) -> QNetworkReply * {
            ++requestCount;
            return nullptr;
        });

        SharingController controller;
        QSignalSpy internalLinkSpy{&controller, &SharingController::internalLinkResolved};
        controller.requestInternalLink("42"_L1);
        QCOMPARE(internalLinkSpy.size(), 0);

        controller.setAccount(fakeFolder.account());
        fakeFolder.account()->setCapabilities({});
        controller.requestInternalLink("42"_L1);
        QCOMPARE(internalLinkSpy.size(), 1);
        QCOMPARE(internalLinkSpy.at(0).at(0).toString(), u"https://example.com/nextcloud/index.php/f/42"_s);

        fakeFolder.account()->setCapabilities({{u"globalscale"_s, QVariantMap{{u"token"_s, u"abc123"_s}}}});
        controller.requestInternalLink("42"_L1);
        QCOMPARE(internalLinkSpy.size(), 2);
        QCOMPARE(internalLinkSpy.at(1).at(0).toString(), u"https://example.com/nextcloud/index.php/gf/abc123/42"_s);

        controller.requestInternalLink({});
        QVERIFY(!controller.internalLinkError().isEmpty());
        QCOMPARE(internalLinkSpy.size(), 2);

        fakeFolder.account()->setCapabilities({});
        controller.requestInternalLink("99"_L1);
        QCOMPARE(internalLinkSpy.size(), 3);
        QCOMPARE(internalLinkSpy.at(2).at(0).toString(), u"https://example.com/nextcloud/index.php/f/99"_s);
        QVERIFY(controller.internalLinkError().isEmpty());
        QCOMPARE(requestCount, 0);
    }

    void sharingControllerCleansUpDraftWhenInitialRecipientFails()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto cleanupRequests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto path = request.url().path();
            if (path.endsWith("/recipient"_L1)) {
                return new FakePayloadReply{operation,
                                            request,
                                            R"json({
                    "ocs": {
                        "meta": {"status": "failure", "statuscode": 400, "message": "Recipient rejected"},
                        "data": {}
                    }
                })json",
                                            this};
            }

            if (request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() == "DELETE") {
                ++cleanupRequests;
                return new FakePayloadReply{operation,
                                            request,
                                            R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 204, "message": "OK"},
                        "data": {}
                    }
                })json",
                                            this};
            }

            const auto statusCode = path.endsWith("/api/v1/share"_L1) ? 201 : 200;
            return new FakePayloadReply{operation,
                                        request,
                                        QString{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": %1, "message": "OK"},
                        "data": {"id": "share-1", "state": "draft"}
                    }
                })json"}
                                            .arg(statusCode)
                                            .toUtf8(),
                                        this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        QSignalSpy shareCreatedSpy{&controller, &SharingController::shareCreated};

        controller.createShareForRecipient("42"_L1, "user"_L1, "alice"_L1);

        QTRY_COMPARE(controller.shareCreationError(), "Recipient rejected"_L1);
        QTRY_COMPARE(cleanupRequests, 1);
        QVERIFY(controller.shares().isEmpty());
        QVERIFY(shareCreatedSpy.isEmpty());
        QVERIFY(!controller.creatingShare());
    }

    void sharingControllerReportsAddedRecipientAndUpdatesShare()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto recipientRequestBody = QJsonObject{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            const auto addingRecipient = request.url().path().endsWith("/recipient"_L1);
            if (addingRecipient && outgoingData) {
                if (!outgoingData->isOpen()) {
                    outgoingData->open(QIODevice::ReadOnly);
                }
                recipientRequestBody = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                outgoingData->reset();
            }

            const auto response = addingRecipient ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": {
                            "id": "share-1",
                            "state": "active",
                            "recipients": [{
                                "class": "user-class",
                                "display_name": "Alice",
                                "value": "alice",
                                "instance": "cloud.example.com"
                            }]
                        }
                    }
                })json"}
                                                  : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{
                            "id": "share-1",
                            "state": "active",
                            "properties": [{
                                "class": "note-property",
                                "display_name": "Note to recipients",
                                "type": "string"
                            }],
                            "recipients": []
                        }]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        auto addedShare = QPointer<Share>{};
        connect(&controller, &SharingController::recipientAdded, this, [&addedShare](Share *share) {
            addedShare = share;
        });
        controller.addRecipient(controller.shares().constFirst(), "user-class"_L1, "alice"_L1, "cloud.example.com"_L1);

        QTRY_VERIFY(addedShare);
        QCOMPARE(addedShare, controller.shares().constFirst());
        QCOMPARE(addedShare->recipients().size(), 1);
        QCOMPARE(addedShare->recipients().constFirst()->displayName(), "Alice"_L1);
        QCOMPARE(addedShare->recipients().constFirst()->instance(), std::optional<QString>{"cloud.example.com"_L1});
        QCOMPARE(addedShare->properties().size(), 1);
        QCOMPARE(addedShare->properties().constFirst()->displayName(), "Note to recipients"_L1);
        QCOMPARE(recipientRequestBody, (QJsonObject{{"class"_L1, "user-class"_L1}, {"value"_L1, "alice"_L1}, {"instance"_L1, "cloud.example.com"_L1}}));
    }

    void sharingControllerRemovesRecipientAndPreservesItsIdentity()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto removalQuery = QList<QPair<QString, QString>>{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto removingRecipient = request.url().path().endsWith("/recipient"_L1)
                && (operation == QNetworkAccessManager::DeleteOperation || request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() == "DELETE");
            if (removingRecipient) {
                removalQuery = QUrlQuery{request.url()}.queryItems();
                removalQuery.removeAll({"format"_L1, "json"_L1});
                std::ranges::sort(removalQuery);
            }

            const auto response = removingRecipient ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": {
                            "id": "share-1",
                            "state": "active",
                            "recipients": []
                        }
                    }
                })json"}
                                                    : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{
                            "id": "share-1",
                            "state": "active",
                            "recipients": [{
                                "class": "federated-user",
                                "display_name": "Alice",
                                "value": "alice",
                                "instance": "cloud.example.com"
                            }]
                        }]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy removedSpy{&controller, &SharingController::recipientRemoved};
        controller.removeRecipient(controller.shares().constFirst(), "federated-user"_L1, "alice"_L1, "cloud.example.com"_L1);

        QVERIFY(removedSpy.wait());
        QCOMPARE(controller.shares().constFirst()->recipients().size(), 0);
        QCOMPARE(removalQuery,
                 (QList<QPair<QString, QString>>{{"class"_L1, "federated-user"_L1}, {"instance"_L1, "cloud.example.com"_L1}, {"value"_L1, "alice"_L1}}));
    }

    void sharingControllerGeneratesAndAppliesRecipientSecret()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto secretRequestBody = QJsonObject{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            const auto path = request.url().path();
            const auto settingSecret = path.endsWith("/recipient/secret"_L1);
            if (settingSecret && outgoingData) {
                if (!outgoingData->isOpen()) {
                    outgoingData->open(QIODevice::ReadOnly);
                }
                secretRequestBody = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                outgoingData->reset();
            }

            auto data = QJsonValue{QJsonArray{QJsonObject{
                {"id"_L1, "share-1"_L1},
                {"state"_L1, "active"_L1},
                {"recipients"_L1,
                 QJsonArray{QJsonObject{
                     {"class"_L1, "federated-user"_L1},
                     {"display_name"_L1, "Alice"_L1},
                     {"value"_L1, "alice"_L1},
                     {"instance"_L1, "cloud.example.com"_L1},
                     {"secret"_L1, QJsonObject{{"updatable"_L1, true}}},
                 }}},
            }}};
            if (path.endsWith("/secret"_L1) && !settingSecret) {
                data = "generated-secret"_L1;
            } else if (settingSecret) {
                data = QJsonObject{
                    {"id"_L1, "share-1"_L1},
                    {"state"_L1, "active"_L1},
                    {"recipients"_L1,
                     QJsonArray{QJsonObject{
                         {"class"_L1, "federated-user"_L1},
                         {"display_name"_L1, "Alice"_L1},
                         {"value"_L1, "alice"_L1},
                         {"instance"_L1, "cloud.example.com"_L1},
                         {"secret"_L1,
                          QJsonObject{
                              {"updatable"_L1, true},
                              {"url"_L1, "https://cloud.example.com/s/generated-secret"_L1},
                          }},
                     }}},
                };
            }

            const auto response = QJsonDocument{
                QJsonObject{
                    {"ocs"_L1,
                     QJsonObject{
                         {"meta"_L1,
                          QJsonObject{
                              {"status"_L1, "ok"_L1},
                              {"statuscode"_L1, 200},
                              {"message"_L1, "OK"_L1},
                          }},
                         {"data"_L1, data},
                     }},
                }}.toJson(QJsonDocument::Compact);
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy updatedSpy{&controller, &SharingController::recipientSecretUpdated};
        controller.updateRecipientSecret(controller.shares().constFirst(), "federated-user"_L1, "alice"_L1, "cloud.example.com"_L1);

        QVERIFY(updatedSpy.wait());
        QCOMPARE(secretRequestBody,
                 (QJsonObject{{"class"_L1, "federated-user"_L1},
                              {"value"_L1, "alice"_L1},
                              {"secret"_L1, "generated-secret"_L1},
                              {"instance"_L1, "cloud.example.com"_L1}}));
        QCOMPARE(controller.shares().constFirst()->recipients().constFirst()->secretUrl(),
                 std::optional<QString>{"https://cloud.example.com/s/generated-secret"_L1});
    }

    void sharingControllerReportsRecipientOperationFailures()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto loadingShares = request.url().path().endsWith("/shares"_L1);
            const auto response = loadingShares ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "active"}]
                    }
                })json"}
                                                : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "failure", "statuscode": 400, "message": "Recipient rejected"},
                        "data": {}
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy removalFailedSpy{&controller, &SharingController::recipientRemovalFailed};
        controller.removeRecipient(controller.shares().constFirst(), "user-class"_L1, "alice"_L1);
        QVERIFY(removalFailedSpy.wait());
        QCOMPARE(removalFailedSpy.constFirst().at(1).toString(), "Recipient rejected"_L1);

        QSignalSpy secretFailedSpy{&controller, &SharingController::recipientSecretUpdateFailed};
        controller.updateRecipientSecret(controller.shares().constFirst(), "user-class"_L1, "alice"_L1);
        QVERIFY(secretFailedSpy.wait());
        QCOMPARE(secretFailedSpy.constFirst().at(1).toString(), "Recipient rejected"_L1);
    }

    void sharingControllerSetsShareProperty()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto propertyRequestBody = QJsonObject{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            const auto settingProperty = request.url().path().endsWith("/property"_L1);
            if (settingProperty && outgoingData) {
                if (!outgoingData->isOpen()) {
                    outgoingData->open(QIODevice::ReadOnly);
                }
                propertyRequestBody = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                outgoingData->reset();
            }

            const auto response = settingProperty ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": {
                            "id": "share-1",
                            "state": "active",
                            "properties": [{
                                "class": "note-property",
                                "display_name": "Note to recipients",
                                "type": "string",
                                "value": "Updated note"
                            }]
                        }
                    }
                })json"}
                                                  : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{
                            "id": "share-1",
                            "state": "active",
                            "properties": [{
                                "class": "note-property",
                                "display_name": "Note to recipients",
                                "type": "string",
                                "value": "Original note"
                            }]
                        }]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        QCOMPARE(controller.shares().constFirst()->properties().constFirst()->value().toString(), "Original note"_L1);

        QSignalSpy propertyUpdatedSpy{&controller, &SharingController::propertyUpdated};
        controller.setProperty(controller.shares().constFirst(), "note-property"_L1, "Updated note"_L1);

        QTRY_COMPARE(propertyUpdatedSpy.size(), 1);
        QCOMPARE(controller.shares().constFirst()->properties().constFirst()->value().toString(), "Updated note"_L1);
        QCOMPARE(propertyRequestBody, (QJsonObject{{"class"_L1, "note-property"_L1}, {"value"_L1, "Updated note"_L1}}));
    }

    void sharingControllerReportsPermissionUpdateFailures()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto response = request.url().path().endsWith("/shares"_L1) ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "active"}]
                    }
                })json"}
                                                                              : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "failure", "statuscode": 400, "message": "Permission rejected"},
                        "data": {}
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy permissionFailedSpy{&controller, &SharingController::permissionUpdateFailed};
        const auto share = controller.shares().constFirst();
        controller.setPermission(share, "permission-class"_L1, true);
        QTRY_COMPARE(permissionFailedSpy.size(), 1);
        QCOMPARE(permissionFailedSpy.constFirst().at(0).value<Share *>(), share);
        QCOMPARE(permissionFailedSpy.constFirst().at(1).toString(), "Permission rejected"_L1);

        controller.setPermissionPreset(share, "preset-class"_L1);
        QTRY_COMPARE(permissionFailedSpy.size(), 2);
        QCOMPARE(permissionFailedSpy.constLast().at(0).value<Share *>(), share);
        QCOMPARE(permissionFailedSpy.constLast().at(1).toString(), "Permission rejected"_L1);

        QSignalSpy recipientPermissionFailedSpy{&controller, &SharingController::recipientPermissionUpdateFailed};
        controller.setRecipientPermission(share, "user-class"_L1, "alice"_L1, {}, "permission-class"_L1, true);
        QTRY_COMPARE(recipientPermissionFailedSpy.size(), 1);
        QCOMPARE(recipientPermissionFailedSpy.constFirst().at(0).value<Share *>(), share);
        QCOMPARE(recipientPermissionFailedSpy.constFirst().at(1).toString(), "Permission rejected"_L1);
    }

    void sharingControllerReportsPermissionNetworkFailures()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestCount = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requestCount;
            if (requestCount == 1) {
                return static_cast<QNetworkReply *>(new FakePayloadReply{operation,
                                                                         request,
                                                                         R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "active"}]
                    }
                })json",
                                                                         this});
            }
            return static_cast<QNetworkReply *>(new FakeErrorReply{operation, request, this, 500});
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);

        QSignalSpy permissionFailedSpy{&controller, &SharingController::permissionUpdateFailed};
        const auto share = controller.shares().constFirst();
        controller.setPermission(share, "permission-class"_L1, true);
        QTRY_COMPARE(permissionFailedSpy.size(), 1);
        QVERIFY(!permissionFailedSpy.constFirst().at(1).toString().isEmpty());
    }

    void sharingControllerActivatesDraftShare()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto stateRequestBody = QJsonObject{};
        auto stateRequestVerb = QByteArray{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *outgoingData) {
            const auto settingState = request.url().path().endsWith("/state"_L1);
            if (settingState) {
                stateRequestVerb = request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
                if (stateRequestVerb.isEmpty() && operation == QNetworkAccessManager::PutOperation) {
                    stateRequestVerb = "PUT";
                }
                if (outgoingData) {
                    if (!outgoingData->isOpen()) {
                        outgoingData->open(QIODevice::ReadOnly);
                    }
                    stateRequestBody = QJsonDocument::fromJson(outgoingData->peek(outgoingData->bytesAvailable())).object();
                    outgoingData->reset();
                }
            }

            const auto response = settingState ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": {"id": "share-1", "state": "active"}
                    }
                })json"}
                                               : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "draft"}]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        const auto share = controller.shares().constFirst();
        QCOMPARE(share->state(), Share::State::Draft);

        QSignalSpy activatedSpy{&controller, &SharingController::shareActivated};
        QSignalSpy activationFailedSpy{&controller, &SharingController::shareActivationFailed};
        controller.activateShare(share);

        QTRY_COMPARE(activatedSpy.size(), 1);
        QVERIFY(activationFailedSpy.isEmpty());
        QCOMPARE(share->state(), Share::State::Active);
        QCOMPARE(stateRequestVerb, "PUT");
        QCOMPARE(stateRequestBody, (QJsonObject{{"state"_L1, "active"_L1}}));

        controller.activateShare(share);
        QTest::qWait(10);
        QCOMPARE(activatedSpy.size(), 1);
    }

    void sharingControllerWaitsForDraftUpdatesBeforeActivation()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto stateRequests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto path = request.url().path();
            if (path.endsWith("/property"_L1)) {
                return static_cast<QNetworkReply *>(new FakePayloadReply{operation,
                                                                         request,
                                                                         R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": {
                            "id": "share-1",
                            "state": "draft",
                            "properties": [{
                                "class": "note-property",
                                "display_name": "Note to recipients",
                                "type": "string",
                                "value": "Saved before activation"
                            }]
                        }
                    }
                })json",
                                                                         100,
                                                                         this});
            }

            if (path.endsWith("/state"_L1)) {
                ++stateRequests;
                return static_cast<QNetworkReply *>(new FakePayloadReply{operation,
                                                                         request,
                                                                         R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": {
                            "id": "share-1",
                            "state": "active",
                            "properties": [{
                                "class": "note-property",
                                "display_name": "Note to recipients",
                                "type": "string",
                                "value": "Saved before activation"
                            }]
                        }
                    }
                })json",
                                                                         this});
            }

            return static_cast<QNetworkReply *>(new FakePayloadReply{operation,
                                                                     request,
                                                                     R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{
                            "id": "share-1",
                            "state": "draft",
                            "properties": [{
                                "class": "note-property",
                                "display_name": "Note to recipients",
                                "type": "string"
                            }]
                        }]
                    }
                })json",
                                                                     this});
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        const auto share = controller.shares().constFirst();

        QSignalSpy activatedSpy{&controller, &SharingController::shareActivated};
        controller.setProperty(share, "note-property"_L1, "Saved before activation"_L1);
        controller.activateShare(share);

        QTest::qWait(20);
        QCOMPARE(stateRequests, 0);
        QCOMPARE(share->state(), Share::State::Draft);

        QTRY_COMPARE(activatedSpy.size(), 1);
        QCOMPARE(stateRequests, 1);
        QCOMPARE(share->state(), Share::State::Active);
        QCOMPARE(share->properties().constFirst()->value().toString(), "Saved before activation"_L1);
    }

    void sharingControllerDoesNotActivateAfterPendingDraftUpdateFails()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto stateRequests = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto path = request.url().path();
            if (path.endsWith("/property"_L1)) {
                return new FakePayloadReply{operation,
                                            request,
                                            R"json({
                    "ocs": {
                        "meta": {"status": "failure", "statuscode": 400, "message": "Note rejected"},
                        "data": {}
                    }
                })json",
                                            100,
                                            this};
            }

            if (path.endsWith("/state"_L1)) {
                ++stateRequests;
            }

            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "draft"}]
                    }
                })json",
                                        this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        const auto share = controller.shares().constFirst();

        QSignalSpy propertyFailedSpy{&controller, &SharingController::propertyUpdateFailed};
        QSignalSpy activationFailedSpy{&controller, &SharingController::shareActivationFailed};
        controller.setProperty(share, "note-property"_L1, "Rejected note"_L1);
        controller.activateShare(share);

        QTRY_COMPARE(propertyFailedSpy.size(), 1);
        QTRY_COMPARE(activationFailedSpy.size(), 1);
        QCOMPARE(stateRequests, 0);
        QCOMPARE(share->state(), Share::State::Draft);
    }

    void sharingControllerReportsShareActivationFailure()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto settingState = request.url().path().endsWith("/state"_L1);
            const auto response = settingState ? QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "failure", "statuscode": 400, "message": "Share rejected"},
                        "data": {}
                    }
                })json"}
                                               : QByteArray{R"json({
                    "ocs": {
                        "meta": {"status": "ok", "statuscode": 200, "message": "OK"},
                        "data": [{"id": "share-1", "state": "draft"}]
                    }
                })json"};
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        controller.initialize("42"_L1);
        QTRY_COMPARE(controller.shares().size(), 1);
        const auto share = controller.shares().constFirst();

        QSignalSpy activatedSpy{&controller, &SharingController::shareActivated};
        QSignalSpy activationFailedSpy{&controller, &SharingController::shareActivationFailed};
        controller.activateShare(share);

        QTRY_COMPARE(activationFailedSpy.size(), 1);
        QVERIFY(activatedSpy.isEmpty());
        QCOMPARE(share->state(), Share::State::Draft);
        QCOMPARE(activationFailedSpy.constFirst().at(0).value<Share *>(), share);
        QCOMPARE(activationFailedSpy.constFirst().at(1).toString(), "Share rejected"_L1);
    }

    void sharingControllerCleansUpShareWhenAttachingSourceFails()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestPaths = QStringList{};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto path = request.url().path();
            requestPaths.append(path);

            auto statusCode = 200;
            auto message = "OK"_L1;
            if (path.endsWith("/api/v1/share"_L1)) {
                statusCode = 201;
            } else if (path.endsWith("/source"_L1)) {
                statusCode = 400;
                message = "Source rejected"_L1;
            } else if (path.endsWith("/api/v1/share/share-1"_L1)) {
                statusCode = 204;
            }

            const auto response = QString{R"json({
                "ocs": {
                    "meta": {
                        "status": "%1",
                        "statuscode": %2,
                        "message": "%3"
                    },
                    "data": {
                        "id": "share-1",
                        "state": "draft"
                    }
                }
            })json"}
                                      .arg(statusCode >= 400 ? "failure"_L1 : "ok"_L1)
                                      .arg(statusCode)
                                      .arg(message)
                                      .toUtf8();
            return new FakePayloadReply{operation, request, response, this};
        });

        SharingController controller;
        controller.setAccount(fakeFolder.account());
        QSignalSpy sharesChangedSpy{&controller, &SharingController::sharesChanged};

        controller.createShareForRecipient("42"_L1, "user"_L1, "alice"_L1);

        QTRY_COMPARE(requestPaths.size(), 3);
        QVERIFY(!controller.creatingShare());
        QCOMPARE(controller.shareCreationError(), "Source rejected"_L1);
        QVERIFY(controller.shares().isEmpty());
        QVERIFY(sharesChangedSpy.isEmpty());
        QVERIFY(requestPaths.at(0).endsWith("/api/v1/share"_L1));
        QVERIFY(requestPaths.at(1).endsWith("/api/v1/share/share-1/source"_L1));
        QVERIFY(requestPaths.at(2).endsWith("/api/v1/share/share-1"_L1));
    }

    void operationSpecificStatusCodesAreEnforced()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {
                        "status": "ok",
                        "statuscode": 200,
                        "message": "OK"
                    },
                    "data": {}
                }
            })json",
                                        this};
        });

        const auto jobs = QList<UnifiedSharingRequest *>{
            new CreateShareJob{fakeFolder.account()},
            new DeleteShareJob{fakeFolder.account(), "share-1"_L1},
        };
        for (const auto job : jobs) {
            auto jobFinished = false;
            auto ocsError = false;
            connect(job, &UnifiedSharingRequest::jobFinished, this, [&](const QJsonDocument &, int) {
                jobFinished = true;
            });
            connect(job, &UnifiedSharingRequest::ocsError, this, [&](int, const QString &) {
                ocsError = true;
            });

            job->start();

            QTRY_VERIFY(ocsError);
            QVERIFY(!jobFinished);
        }
    }

    void typedJobsParseTheirResults()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            const auto path = request.url().path();
            auto data = QByteArray{R"json({"id":"share-1","state":"active"})json"};
            if (path.endsWith("/recipients"_L1)) {
                data = R"json([{"label":"Alice"}])json";
            } else if (path.endsWith("/secret"_L1)) {
                data = R"json("generated-secret")json";
            } else if (path.endsWith("/shares"_L1)) {
                data = R"json([{"id":"share-1","state":"active"},{"id":"share-2","state":"draft"}])json";
            }

            auto statusCode = 200;
            const auto customVerb = request.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if ((operation == QNetworkAccessManager::DeleteOperation || customVerb == "DELETE") && !path.endsWith("/source"_L1)
                && !path.endsWith("/recipient"_L1)) {
                statusCode = 204;
            } else if (operation == QNetworkAccessManager::PostOperation && path.endsWith("/share"_L1)) {
                statusCode = 201;
            }
            const auto payload = QString{R"json({"ocs":{"meta":{"status":"ok","statuscode":%1,"message":"OK"},"data":%2}})json"}
                                     .arg(statusCode)
                                     .arg(QString::fromUtf8(data))
                                     .toUtf8();
            return new FakePayloadReply{operation, request, payload, this};
        });

        const auto account = fakeFolder.account();

        auto createdShare = std::unique_ptr<Share>{};
        const auto createJob = new CreateShareJob{account};
        connect(createJob, &CreateShareJob::shareCreated, this, [&](const QJsonDocument &json) {
            createdShare = Share::fromJson(json, account);
        });
        createJob->start();
        QTRY_VERIFY(createdShare);
        QCOMPARE(createdShare->id(), "share-1"_L1);

        auto updateReceived = false;
        const auto updateJob = new SetPermissionJob{account, createdShare->id(), "permission-class"_L1, true};
        connect(updateJob, &UpdateShareJob::shareUpdated, this, [&](const QJsonDocument &json) {
            createdShare->updateFromJson(json);
            updateReceived = true;
        });
        updateJob->start();
        QTRY_VERIFY(updateReceived);
        QCOMPARE(createdShare->state(), Share::State::Active);

        auto recipients = QJsonArray{};
        const auto searchJob = new SearchRecipientsJob{account, "ali"_L1, 0, 10};
        QCOMPARE(searchJob->timeoutMsec(), 10'000);
        connect(searchJob, &SearchRecipientsJob::recipientsFound, this, [&](const QJsonArray &result) {
            recipients = result;
        });
        searchJob->start();
        QTRY_COMPARE(recipients.size(), 1);
        QCOMPARE(recipients.at(0).toObject().value("label"_L1).toString(), "Alice"_L1);

        auto generatedSecret = QString{};
        const auto secretJob = new GenerateSecretJob{account};
        connect(secretJob, &GenerateSecretJob::secretGenerated, this, [&](const QString &secret) {
            generatedSecret = secret;
        });
        secretJob->start();
        QTRY_COMPARE(generatedSecret, "generated-secret"_L1);

        auto fetchedShare = std::unique_ptr<Share>{};
        const auto getShareJob = new GetShareJob{account, "share-1"_L1};
        connect(getShareJob, &GetShareJob::shareJsonFetched, this, [&](const QJsonDocument &json) {
            fetchedShare = Share::fromJson(json, account);
        });
        getShareJob->start();
        QTRY_VERIFY(fetchedShare);
        QCOMPARE(fetchedShare->id(), "share-1"_L1);

        auto fetchedShares = std::vector<std::unique_ptr<Share>>{};
        const auto getSharesJob = new GetSharesJob{account};
        connect(getSharesJob, &GetSharesJob::sharesFetched, this, [&](const QJsonDocument &json) {
            fetchedShares.clear();
            const auto data = json.object().value("ocs"_L1).toObject().value("data"_L1).toArray();
            for (const auto &value : data) {
                const auto shareJson = QJsonDocument{QJsonObject{{"ocs"_L1, QJsonObject{{"data"_L1, value}}}}};
                fetchedShares.emplace_back(Share::fromJson(shareJson, account));
            }
        });
        getSharesJob->start();
        QTRY_VERIFY(fetchedShares.size() == 2);
        QCOMPARE(fetchedShares.at(0)->id(), "share-1"_L1);
        QCOMPARE(fetchedShares.at(1)->id(), "share-2"_L1);

        auto deleted = false;
        const auto deleteJob = new DeleteShareJob{account, createdShare->id()};
        connect(deleteJob, &DeleteShareJob::jobFinished, this, [&](const QJsonDocument &, int) {
            deleted = true;
        });
        deleteJob->start();
        QTRY_VERIFY(deleted);
    }

    void ocsErrorsAreSeparateFromSuccessfulResults()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {
                        "status": "failure",
                        "statuscode": 400,
                        "message": "Invalid permission"
                    },
                    "data": {
                        "id": "changed-share",
                        "state": "active"
                    }
                }
            })json",
                                        this};
        });

        auto jobFinished = false;
        auto ocsError = false;
        const auto job = new UnifiedSharingRequest{fakeFolder.account(), "/ocs/v2.php/apps/sharing/api/v1/share"_L1, "GET"_ba};
        connect(job, &UnifiedSharingRequest::jobFinished, this, [&](const QJsonDocument &, int) {
            jobFinished = true;
        });
        connect(job, &UnifiedSharingRequest::ocsError, this, [&](int, const QString &) {
            ocsError = true;
        });

        job->start();

        QTRY_VERIFY(ocsError);
        QVERIFY(!jobFinished);
    }

    void failedUpdatesDoNotMutateShares()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakePayloadReply{operation,
                                        request,
                                        R"json({
                "ocs": {
                    "meta": {
                        "status": "failure",
                        "statuscode": 400,
                        "message": "Invalid update"
                    },
                    "data": {
                        "id": "changed-share",
                        "state": "active"
                    }
                }
            })json",
                                        this};
        });

        const auto account = fakeFolder.account();
        auto share = Share::fromJson(QJsonDocument::fromJson(R"json({"ocs":{"data":{"id":"share-1","state":"draft"}}})json"), account);
        const auto jobs = QList<UpdateShareJob *>{
            new AddSourceJob{account, share->id(), "42"_L1},
            new RemoveSourceJob{account, share->id(), "42"_L1},
            new AddRecipientJob{account, share->id(), "recipient-class"_L1, "alice"_L1},
            new RemoveRecipientJob{account, share->id(), "recipient-class"_L1, "alice"_L1},
            new SetRecipientSecretJob{account, share->id(), "recipient-class"_L1, "alice"_L1, "secret"_L1},
            new SetPropertyJob{account, share->id(), "property-class"_L1, "value"_L1},
            new SetPermissionJob{account, share->id(), "permission-class"_L1, true},
            new SetPermissionPresetJob{account, share->id(), "preset-class"_L1},
            new SetShareStateJob{account, share->id(), Share::State::Active},
        };

        for (const auto job : jobs) {
            auto shareUpdated = false;
            auto ocsError = false;
            connect(job, &UpdateShareJob::shareUpdated, this, [&](const QJsonDocument &) {
                shareUpdated = true;
            });
            connect(job, &UpdateShareJob::ocsError, this, [&](int, const QString &) {
                ocsError = true;
            });

            job->start();

            QTRY_VERIFY(ocsError);
            QVERIFY(!shareUpdated);
            QCOMPARE(share->id(), "share-1"_L1);
            QCOMPARE(share->state(), Share::State::Draft);
        }

    }

    void requestLogContextOmitsUrlUserInfo()
    {
        const auto request = QNetworkRequest{QUrl{u"https://fixture-user:fixture-value@example.invalid/status.php"_s}};
        const auto reply = FakeErrorReply{QNetworkAccessManager::GetOperation, request, nullptr, 500};
        QCOMPARE(HttpLogger::requestLogContext(reply), u"https://example.invalid/status.php"_s);
    }

    void transportLogsOnlyShareRequestMetadata_data()
    {
        QTest::addColumn<int>("httpStatus");
        QTest::addColumn<QByteArray>("ocsData");

        QTest::newRow("success") << 200 << R"json({"ocs":{"meta":{"statuscode":200},"data":[{"id":"fixture-share-result"}]}})json"_ba;
        QTest::newRow("failure") << 400 << R"json({"ocs":{"meta":{"statuscode":400,"message":"fixture-server-message"}}})json"_ba;
    }

    void transportLogsOnlyShareRequestMetadata()
    {
        QFETCH(int, httpStatus);
        QFETCH(QByteArray, ocsData);

        auto server = QTcpServer{};
        QVERIFY2(server.listen(QHostAddress::LocalHost), qPrintable(server.errorString()));
        const auto response = QByteArray{"HTTP/1.1 "_ba + QByteArray::number(httpStatus) + " fixture-http-reason\r\n"
            "Content-Type: application/json\r\n"
            "X-Fixture: fixture-response-header\r\n"
            "Connection: close\r\n"
            "Content-Length: " + QByteArray::number(ocsData.size()) + "\r\n\r\n" + ocsData};
        auto request = QByteArray{};
        const auto acceptConnection = [&] {
            const auto socket = server.nextPendingConnection();
            const auto readRequest = [&, socket] {
                const auto alreadyComplete = request.contains("\r\n\r\n"_ba);
                request += socket->readAll();
                if (!alreadyComplete && request.contains("\r\n\r\n"_ba)) {
                    socket->write(response);
                    socket->disconnectFromHost();
                }
            };
            connect(socket, &QTcpSocket::readyRead, socket, readRequest);
        };
        connect(&server, &QTcpServer::pendingConnectionAvailable, &server, acceptConnection);

        auto account = Account::create();
        account->setCredentials(new WebFlowCredentials);
        const auto manager = account->networkAccessManager();
        account->setUrl(QUrl{u"http://127.0.0.1:%1"_s.arg(server.serverPort())});
        manager->setProxy(QNetworkProxy{QNetworkProxy::NoProxy});

        const auto logger = Logger::instance();
        const auto logRules = QSet<QString>{u"sync.httplogger.info=true"_s, u"nextcloud.gui.sharing.share.debug=true"_s};
        logger->addLogRule(logRules);
        const auto restoreLogRules = qScopeGuard([&] {
            logger->removeLogRule(logRules);
        });
        static thread_local auto messages = QList<QPair<QByteArray, QString>>{};
        messages.clear();
        const auto previousHandler = qInstallMessageHandler([](QtMsgType, const QMessageLogContext &context, const QString &message) {
            static constexpr auto categories = std::array{
                QByteArrayView{"sync.httplogger"},
                QByteArrayView{"nextcloud.sync.accessmanager"},
                QByteArrayView{"nextcloud.sync.networkjob"},
                QByteArrayView{"nextcloud.gui.sharing.ocs"},
                QByteArrayView{"nextcloud.gui.sharing.share"},
                QByteArrayView{"nextcloud.sync.credentials.webflow"},
            };
            const auto category = QByteArrayView{context.category};
            if (std::ranges::find(categories, category) != categories.end()) {
                messages.emplaceBack(category.toByteArray(), message);
            }
        });
        const auto restoreLogHandler = qScopeGuard([previousHandler] {
            qInstallMessageHandler(previousHandler);
        });

        const auto job = new GetSharesJob{account, u"example-type"_s, u"fixture-source-value"_s};
        const auto cleanupJob = qScopeGuard([job = QPointer{job}] {
            delete job.data();
        });
        QSignalSpy sharesFetched{job, &GetSharesJob::sharesFetched};
        QSignalSpy networkError{job, &GetSharesJob::networkError};
        QSignalSpy ocsError{job, &GetSharesJob::ocsError};
        job->start();
        const auto requestId = job->requestId();
        QVERIFY(!requestId.isEmpty());
        QTRY_COMPARE(sharesFetched.size() + ocsError.size(), 1);
        QVERIFY(request.startsWith("GET /ocs/v2.php/apps/sharing/api/v1/shares?"_ba));
        QVERIFY(request.contains("filterSourceTypeValue=fixture-source-value"_ba));
        const auto requestIdHeader = QByteArray{"x-request-id: "_ba + requestId.toLower()};
        QVERIFY(request.toLower().contains(requestIdHeader));

        if (httpStatus == 200) {
            QVERIFY(ocsError.isEmpty());
            QVERIFY(networkError.isEmpty());
            const auto document = sharesFetched.constFirst().constFirst().value<QJsonDocument>();
            const auto shares = document.object().value("ocs"_L1).toObject().value("data"_L1).toArray();
            QCOMPARE(shares.size(), 1);
            const auto shareData = QJsonObject{{"data"_L1, shares.at(0)}};
            const auto share = Share::fromJson(QJsonDocument{QJsonObject{{"ocs"_L1, shareData}}}, account);
            QCOMPARE(share->id(), "fixture-share-result"_L1);
        } else {
            QVERIFY(sharesFetched.isEmpty());
            QCOMPARE(networkError.size(), 1);
            const auto error = ocsError.constFirst();
            QCOMPARE(error.at(0).toInt(), httpStatus);
            QCOMPARE(error.at(1).toString(), "fixture-server-message"_L1);
        }

        const auto traceId = QString::fromLatin1(requestId);
        const auto status = QRegularExpression{uR"(\b%1\b)"_s.arg(httpStatus)};
        const auto hasStatus = [&](QString metadata) {
            metadata.remove(traceId);
            return metadata.contains(status);
        };
        const auto logged = [&](QByteArrayView category, bool requireStatus = false) {
            return std::ranges::any_of(messages, [&](const auto &entry) {
                return entry.first == category && entry.second.contains(traceId) && (!requireStatus || hasStatus(entry.second));
            });
        };

        auto httpTrace = QStringList{};
        for (const auto &[category, message] : messages) {
            QVERIFY2(!message.contains("fixture-"_L1), qPrintable(message));
            if (category == "sync.httplogger"_ba) {
                httpTrace.append(message);
            }
        }
        QVERIFY(hasCorrelatedHttpTrace(httpTrace, traceId, u"GET", httpStatus));
        QVERIFY(logged("nextcloud.sync.accessmanager"));
        QVERIFY(logged("nextcloud.sync.networkjob"));
        if (httpStatus != 200) {
            QVERIFY(logged("nextcloud.sync.networkjob", true));
            QVERIFY(logged("nextcloud.gui.sharing.ocs", true));
        }
    }

    void networkErrorsAreSeparateFromSuccessfulResults()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeErrorReply{operation, request, this, 500};
        });

        auto jobFinished = false;
        auto networkError = false;
        const auto job = new UnifiedSharingRequest{fakeFolder.account(), "/ocs/v2.php/apps/sharing/api/v1/share"_L1, "GET"_ba};
        connect(job, &UnifiedSharingRequest::jobFinished, this, [&](const QJsonDocument &, int) {
            jobFinished = true;
        });
        connect(job, &UnifiedSharingRequest::networkError, this, [&](QNetworkReply *) {
            networkError = true;
        });

        job->start();

        QTRY_VERIFY(networkError);
        QVERIFY(!jobFinished);
    }

    void timeoutsAreSeparateFromSuccessfulResults()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeHangingReply{operation, request, this};
        });

        auto jobFinished = false;
        auto networkError = false;
        auto timedOut = false;
        const auto job = new UnifiedSharingRequest{fakeFolder.account(), "/ocs/v2.php/apps/sharing/api/v1/share"_L1, "GET"_ba};
        job->setTimeout(10);
        connect(job, &UnifiedSharingRequest::jobFinished, this, [&](const QJsonDocument &, int) {
            jobFinished = true;
        });
        connect(job, &UnifiedSharingRequest::networkError, this, [&](QNetworkReply *reply) {
            networkError = true;
            timedOut = {reply->error() == QNetworkReply::TimeoutError};
        });

        job->start();

        QTRY_VERIFY(networkError);
        QVERIFY(!jobFinished);
        QVERIFY(timedOut);
    }

    void recipientSearchIsDebouncedAndIgnoresStaleResults()
    {
        FakeFolder fakeFolder{{}, {}, {}, false};
        auto requestCount = 0;
        fakeFolder.setServerOverride([&](FakeQNAM::Operation operation, const QNetworkRequest &request, QIODevice *) {
            ++requestCount;
            const auto query = QUrlQuery{request.url()}.queryItemValue("query"_L1);
            const auto payload =
                QString{R"json({"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":[{"display_name":"%1"}]}})json"}.arg(query).toUtf8();
            const auto delay = query == "old"_L1 ? 800 : FakePayloadReply::defaultDelay;
            return new FakePayloadReply{operation, request, payload, delay, this};
        });

        RecipientSearchModel model;
        model.setAccount(fakeFolder.account());
        QAbstractItemModelTester modelTester(&model);
        QVERIFY(!model.fetchOngoing());
        model.setQuery("o"_L1);
        model.setQuery("ol"_L1);
        model.setQuery("old"_L1);

        QTest::qWait(200);
        QCOMPARE(requestCount, 0);
        QTRY_COMPARE_WITH_TIMEOUT(requestCount, 1, 500);
        QVERIFY(model.fetchOngoing());

        model.setQuery("new"_L1);
        QTRY_COMPARE_WITH_TIMEOUT(requestCount, 2, 500);
        QTRY_COMPARE_WITH_TIMEOUT(model.rowCount(), 1, 500);
        QTRY_VERIFY_WITH_TIMEOUT(!model.fetchOngoing(), 500);
        QCOMPARE(model.data(model.index(0), RecipientSearchModel::DisplayNameRole).toString(), "new"_L1);

        QTest::qWait(500);
        QCOMPARE(model.data(model.index(0), RecipientSearchModel::DisplayNameRole).toString(), "new"_L1);
    }
};

QTEST_GUILESS_MAIN(TestUnifiedSharing)

#include "testunifiedsharing.moc"
