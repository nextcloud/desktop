/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "configfile.h"
#include "queueddavmutationjob.h"
#include "syncenginetestutils.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSettings>
#include <QTemporaryDir>
#include <QTest>
#include <QUrlQuery>
#include <QUuid>

#include <memory>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{
constexpr auto queueHeader = "X-NC-Operation-Queue";
constexpr auto modeHeader = "X-NC-Operation-Mode";
constexpr auto requestIdHeader = "X-NC-Operation-Request-Id";
constexpr auto batchId = "ab1234567890abcdab1234567890abcd";
constexpr auto batchPath = "/owncloud/ocs/v2.php/apps/files/api/v1/operation-batches/ab1234567890abcdab1234567890abcd";

QJsonDocument response(const QString &status, const QString &error = {})
{
    return QJsonDocument(
        QJsonObject{{u"ocs"_s,
                     QJsonObject{{u"meta"_s, QJsonObject{{u"status"_s, u"ok"_s}}},
                                 {u"data"_s,
                                  QJsonObject{{u"id"_s, QString::fromLatin1(batchId)},
                                              {u"entries"_s, QJsonArray{QJsonObject{{u"ordinal"_s, 0}, {u"status"_s, status}, {u"error"_s, error}}}}}}}}});
}

FakeJsonReply *discoveryReply(QNetworkAccessManager::Operation op, const QNetworkRequest &req, const QByteArray &mode)
{
    auto *reply = new FakeJsonReply(op, req, nullptr, 200);
    reply->setRawHeader(queueHeader, "1");
    reply->setRawHeader(modeHeader, mode);
    reply->setRawHeader("X-NC-Operation-Replay", "NC-FILE-OP-REPLAY");
    return reply;
}
}

class TestQueuedDavMutation : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void init()
    {
        _config = std::make_unique<QTemporaryDir>();
        QVERIFY(_config->isValid());
        QVERIFY(ConfigFile::setConfDir(_config->path()));
    }

    void discoveryDecidesWhetherToSubmit_data()
    {
        QTest::addColumn<int>("httpStatus");
        QTest::addColumn<QByteArray>("mode");
        QTest::addColumn<QueuedDavMutationJob::Outcome>("expected");
        QTest::newRow("client-mode") << 200 << QByteArray("client") << QueuedDavMutationJob::Outcome::UseLegacy;
        QTest::newRow("unsupported-options") << 405 << QByteArray() << QueuedDavMutationJob::Outcome::UseLegacy;
        QTest::newRow("unauthorized") << 401 << QByteArray() << QueuedDavMutationJob::Outcome::Failed;
        QTest::newRow("forbidden") << 403 << QByteArray() << QueuedDavMutationJob::Outcome::Failed;
        QTest::newRow("throttled") << 429 << QByteArray() << QueuedDavMutationJob::Outcome::Failed;
        QTest::newRow("legacy-server") << 200 << QByteArray() << QueuedDavMutationJob::Outcome::UseLegacy;
        QTest::newRow("service-unavailable") << 503 << QByteArray() << QueuedDavMutationJob::Outcome::Failed;
    }

    void discoveryDecidesWhetherToSubmit()
    {
        QFETCH(int, httpStatus);
        QFETCH(QByteArray, mode);
        QFETCH(QueuedDavMutationJob::Outcome, expected);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto requests = QList<QNetworkRequest>();
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            requests.append(req);
            return mode.isEmpty() ? new FakeJsonReply(op, req, nullptr, httpStatus) : discoveryReply(op, req, mode);
        });
        auto *job = new QueuedDavMutationJob(folder.account(), "DELETE", u"/A/a1"_s, QNetworkRequest(), "00004721ocinstance", this);
        auto completed = QSignalSpy(job, &QueuedDavMutationJob::completed);
        job->start();
        QTRY_COMPARE_EQ(completed.size(), 1);
        QCOMPARE(completed.first().first().value<QueuedDavMutationJob::Outcome>(), expected);
        QCOMPARE(requests.size(), 1);
        QCOMPARE(requests.first().attribute(QNetworkRequest::CustomVerbAttribute).toByteArray(), QByteArray("OPTIONS"));
        QCOMPARE(requests.first().rawHeader(queueHeader), QByteArray("1"));
        QVERIFY(requests.first().rawHeader(requestIdHeader).isEmpty());
    }

    void acceptedIsPolledToWorkerSuccess_data()
    {
        QTest::addColumn<QByteArray>("location");
        QTest::addColumn<bool>("usesLookup");
        QTest::newRow("relative-location") << QByteArray(batchPath) << false;
        QTest::newRow("foreign-location") << QByteArray("https://wrong.example") + batchPath << true;
    }

    void acceptedIsPolledToWorkerSuccess()
    {
        QFETCH(QByteArray, location);
        QFETCH(bool, usesLookup);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        folder.account()->setUrl(QUrl(u"http://localhost/owncloud"_s));
        auto requests = QList<QNetworkRequest>();
        auto pollCount = 0;
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            requests.append(req);
            const auto verb = req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb == "OPTIONS") {
                return discoveryReply(op, req, "server");
            }
            if (verb == "MOVE") {
                auto *reply = new FakeJsonReply(op, req, nullptr, 202);
                reply->setRawHeader("Location", location);
                return reply;
            }
            ++pollCount;
            // Two running polls span the confirmation timeout before the final success.
            const auto state = pollCount == 1 ? u"queued"_s : pollCount <= 3 ? u"running"_s : u"succeeded"_s;
            return new FakeJsonReply(op, req, nullptr, 200, response(state));
        });
        auto mutation = QNetworkRequest();
        mutation.setRawHeader("Destination", "/remote.php/dav/files/test/A/a2");
        auto *job = new QueuedDavMutationJob(folder.account(), "MOVE", u"/A/a1"_s, mutation, "00004721ocinstance", this, std::chrono::milliseconds(1500));
        auto completed = QSignalSpy(job, &QueuedDavMutationJob::completed);
        auto receiptSavedBeforeAcknowledgement = false;
        auto receiptHeldAfterFailedCommit = false;
        auto receiptClearedAfterAcknowledgement = false;
        connect(job, &QueuedDavMutationJob::completed, this, [&, job](auto) {
            QSettings pending(_config->filePath(u"pending-dav-operations.ini"_s), QSettings::IniFormat);
            receiptSavedBeforeAcknowledgement = pending.allKeys().size() == 1;
            receiptHeldAfterFailedCommit = !job->confirmJournalCommit(false) && pending.allKeys().size() == 1;
            job->confirmJournalCommit(true);
            pending.sync();
            receiptClearedAfterAcknowledgement = pending.allKeys().isEmpty();
        });
        job->start();
        QTRY_COMPARE_EQ(pollCount, 1);
        QCOMPARE(completed.size(), 0);
        QTRY_COMPARE_EQ(completed.size(), 1);
        QCOMPARE(completed.first().first().value<QueuedDavMutationJob::Outcome>(), QueuedDavMutationJob::Outcome::Succeeded);
        QVERIFY(receiptSavedBeforeAcknowledgement);
        QVERIFY(receiptHeldAfterFailedCommit);
        QVERIFY(receiptClearedAfterAcknowledgement);
        QCOMPARE(requests.size(), 6);
        QCOMPARE(requests.at(1).rawHeader("Prefer"), QByteArray("respond-async"));
        QCOMPARE(requests.at(1).rawHeader(queueHeader), QByteArray("1"));
        QCOMPARE(requests.at(1).rawHeader("X-NC-Operation-File-Id"), QByteArray("4721"));
        const auto id = QString::fromLatin1(requests.at(1).rawHeader(requestIdHeader));
        QVERIFY(!QUuid::fromString(id).isNull());
        QCOMPARE(requests.at(2).url().host(), u"localhost"_s);
        QCOMPARE(requests.at(2).url().path(),
                 usesLookup ? u"/owncloud/ocs/v2.php/apps/files/api/v1/operation-batches/request/"_s + id : QString::fromLatin1(batchPath));
        QCOMPARE(requests.at(2).rawHeader("OCS-APIRequest"), QByteArray("true"));
        QCOMPARE(QUrlQuery(requests.at(2).url()).queryItemValue(u"format"_s), u"json"_s);
    }

    void multiStatusRequiresCommittedRediscovery_data()
    {
        QTest::addColumn<QByteArray>("verb");
        QTest::newRow("partially-moved-directory") << QByteArray("MOVE");
        QTest::newRow("partially-deleted-directory") << QByteArray("DELETE");
    }

    void multiStatusRequiresCommittedRediscovery()
    {
        QFETCH(QByteArray, verb);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto requests = QList<QByteArray>();
        QByteArray uuid;
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            const auto method =
                op == QNetworkAccessManager::DeleteOperation ? QByteArray("DELETE") : req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            requests.append(method);
            if (method == "OPTIONS") {
                return discoveryReply(op, req, "server");
            }
            if (method == verb) {
                uuid = req.rawHeader(requestIdHeader);
                return new FakeJsonReply(op, req, nullptr, 207);
            }
            return new FakeJsonReply(op, req, nullptr, 500);
        });
        auto mutation = QNetworkRequest();
        if (verb == "MOVE") {
            mutation.setRawHeader("Destination", "/remote.php/dav/files/test/B/A");
        }
        QObject lifetime;
        auto *job = new QueuedDavMutationJob(folder.account(), verb, u"/A"_s, mutation, "00004721ocinstance", &lifetime);
        auto completed = QSignalSpy(job, &QueuedDavMutationJob::completed);
        connect(job, &QueuedDavMutationJob::completed, this, [&](auto outcome) {
            if (outcome != QueuedDavMutationJob::Outcome::Rediscover) {
                return;
            }
            QSettings pending(_config->filePath(u"pending-dav-operations.ini"_s), QSettings::IniFormat);
            QCOMPARE(pending.allKeys().size(), 1);
            const auto key = pending.allKeys().first();
            QVERIFY(!QUuid::fromString(QString::fromLatin1(uuid)).isNull());
            QVERIFY(!job->confirmJournalCommit(false));
            QCOMPARE(pending.value(key).toByteArray(), uuid);
            QVERIFY(job->confirmJournalCommit(true));
            pending.sync();
            QCOMPARE(pending.value(key).toByteArray(), QByteArray("rediscovered:") + uuid);
        });
        job->start();
        QTRY_COMPARE_EQ(completed.size(), 1);
        QCOMPARE(completed.first().first().value<QueuedDavMutationJob::Outcome>(), QueuedDavMutationJob::Outcome::Rediscover);
        QCOMPARE(requests, (QList<QByteArray>{"OPTIONS", verb}));
    }

    void conflictUsesLegacyOnlyOnExplicitModeChange_data()
    {
        QTest::addColumn<QString>("code");
        QTest::addColumn<QueuedDavMutationJob::Outcome>("expected");
        QTest::newRow("mode-changed") << u"operation_mode_changed"_s << QueuedDavMutationJob::Outcome::UseLegacy;
        QTest::newRow("id-conflict") << u"request_id_conflict"_s << QueuedDavMutationJob::Outcome::SynchronousResult;
        QTest::newRow("empty-response") << QString() << QueuedDavMutationJob::Outcome::SynchronousResult;
    }

    void conflictUsesLegacyOnlyOnExplicitModeChange()
    {
        QFETCH(QString, code);
        QFETCH(QueuedDavMutationJob::Outcome, expected);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto requests = QList<QNetworkRequest>();
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            requests.append(req);
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() == "OPTIONS") {
                return discoveryReply(op, req, "server");
            }
            const auto body = code.isEmpty() ? QJsonDocument() : QJsonDocument(QJsonObject{{u"code"_s, code}});
            return new FakeJsonReply(op, req, nullptr, 409, body);
        });
        auto *job = new QueuedDavMutationJob(folder.account(), "DELETE", u"/A/a1"_s, QNetworkRequest(), "00004721ocinstance", this);
        auto completed = QSignalSpy(job, &QueuedDavMutationJob::completed);
        job->start();
        QTRY_COMPARE_EQ(completed.size(), 1);
        QCOMPARE(completed.first().first().value<QueuedDavMutationJob::Outcome>(), expected);
        QCOMPARE(requests.size(), 2);
        QCOMPARE(requests.last().rawHeader("Prefer"), QByteArray("respond-async"));
    }

    void missingReceiptForcesDiscoveryBeforeReusingId_data()
    {
        QTest::addColumn<bool>("expired");
        QTest::addColumn<QByteArray>("recoveryMode");
        QTest::newRow("persisted-before-delivery") << false << QByteArray("server");
        QTest::newRow("switched-to-client") << false << QByteArray("client");
        QTest::newRow("older-extension") << false << QByteArray("legacy");
        QTest::newRow("downgrade-after-options") << false << QByteArray("downgraded");
        QTest::newRow("expired-after-success") << true << QByteArray("server");
    }

    void missingReceiptForcesDiscoveryBeforeReusingId()
    {
        QFETCH(bool, expired);
        QFETCH(QByteArray, recoveryMode);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto requests = QList<QByteArray>();
        QByteArray uuid;
        auto found = false;
        auto replay = false;
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            const auto verb = req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb == "OPTIONS") {
                auto *reply = discoveryReply(op, req, replay && recoveryMode == "client" ? "client" : "server");
                if (replay && recoveryMode == "legacy") {
                    reply->setRawHeader("X-NC-Operation-Replay", QByteArray());
                }
                return reply;
            }
            if (verb == "NC-FILE-OP-REPLAY") {
                if (req.rawHeader("X-NC-Operation-Replay") != "MOVE" || req.rawHeader("Overwrite") != "F") {
                    return new FakeJsonReply(op, req, nullptr, 400);
                }
                requests.append(req.rawHeader(requestIdHeader));
                found = recoveryMode != "downgraded";
                return new FakeJsonReply(op, req, nullptr, found ? 202 : 405);
            }
            if (verb == "MOVE") {
                const auto id = req.rawHeader(requestIdHeader);
                requests.append(id);
                if (uuid.isEmpty()) {
                    uuid = id;
                }
                if (replay) {
                    found = true;
                }
                return new FakeJsonReply(op, req, nullptr, replay || expired ? 202 : 0);
            }
            if (op == QNetworkAccessManager::HeadOperation) {
                return new FakeJsonReply(op, req, nullptr, 404);
            }
            const auto missing = QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, QJsonObject{{u"code"_s, u"operation_batch_not_found"_s}}}}}});
            return new FakeJsonReply(op, req, nullptr, found ? 200 : 404, found ? response(u"succeeded"_s) : missing);
        });
        auto makeJob = [&] {
            auto mutation = QNetworkRequest();
            mutation.setRawHeader("Destination", "/remote.php/dav/files/test/A/renamed");
            return new QueuedDavMutationJob(folder.account(), "MOVE", u"/A/a1"_s, mutation, "00004721ocinstance", this);
        };

        // Stop before receiving a result. The first request either never arrived or its receipt expired.
        auto *first = makeJob();
        first->start();
        QTRY_COMPARE_EQ(requests.size(), 1);
        first->cancel();
        auto *second = makeJob();
        auto completed = QSignalSpy(second, &QueuedDavMutationJob::completed);
        auto journalAcknowledged = false;
        connect(second, &QueuedDavMutationJob::completed, this, [&](auto) {
            QVERIFY(!second->confirmJournalCommit(false));
            journalAcknowledged = second->confirmJournalCommit(true);
        });
        second->start();
        QTRY_COMPARE_EQ(completed.size(), 1);
        QCOMPARE(completed.first().first().value<QueuedDavMutationJob::Outcome>(), QueuedDavMutationJob::Outcome::Rediscover);
        QCOMPARE(requests.size(), 1);
        QVERIFY(journalAcknowledged);
        // Discovery will only request this job again if the same source identity still needs the same move.
        if (expired) {
            return;
        }
        replay = true;
        auto *third = makeJob();
        auto retried = QSignalSpy(third, &QueuedDavMutationJob::completed);
        third->start();
        QTRY_COMPARE_EQ(retried.size(), 1);
        const bool canReplay = recoveryMode == "server";
        QCOMPARE(retried.first().first().value<QueuedDavMutationJob::Outcome>(),
                 canReplay ? QueuedDavMutationJob::Outcome::Succeeded : QueuedDavMutationJob::Outcome::Unconfirmed);
        QCOMPARE(requests.size(), canReplay || recoveryMode == "downgraded" ? 2 : 1);
        QCOMPARE(requests.last(), uuid);
    }

    void completedMoveCanBeRequestedAgainAfterRediscovery()
    {
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        QList<QByteArray> submissions;
        bool moved = false;
        auto mutation = QNetworkRequest();
        mutation.setRawHeader("Destination", "/remote.php/dav/files/test/A/renamed");
        auto makeJob = [&] {
            return new QueuedDavMutationJob(folder.account(), "MOVE", u"/A/a1"_s, mutation, "00004721ocinstance", this);
        };
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            const auto verb = req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb == "OPTIONS") {
                return discoveryReply(op, req, "server");
            }
            if (verb == "MOVE" || verb == "NC-FILE-OP-REPLAY") {
                submissions.append(req.rawHeader(requestIdHeader));
                if (submissions.size() > 1) {
                    moved = verb == "NC-FILE-OP-REPLAY" && req.rawHeader("X-NC-Operation-Replay") == "MOVE" && req.rawHeader("X-NC-Operation-File-Id") == "4721"
                        && req.rawHeader("Overwrite") == "F";
                }
                return new FakeJsonReply(op, req, nullptr, 202);
            }
            if (op == QNetworkAccessManager::HeadOperation) {
                return new FakeJsonReply(op, req, nullptr, moved ? 404 : 200);
            }
            if (req.url().path().endsWith(QString::fromLatin1(submissions.first())) || moved) {
                return new FakeJsonReply(op, req, nullptr, 200, response(u"succeeded"_s));
            }
            const auto missing = QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, QJsonObject{{u"code"_s, u"operation_batch_not_found"_s}}}}}});
            return new FakeJsonReply(op, req, nullptr, 404, missing);
        });
        auto *first = makeJob();
        first->start();
        QTRY_COMPARE_EQ(submissions.size(), 1);
        first->cancel();

        auto *afterReversal = makeJob();
        auto completion = QSignalSpy(afterReversal, &QueuedDavMutationJob::completed);
        connect(afterReversal, &QueuedDavMutationJob::completed, this, [&](auto) {
            QVERIFY(!afterReversal->confirmJournalCommit(false));
            QVERIFY(afterReversal->confirmJournalCommit(true));
        });
        afterReversal->start();
        QTRY_COMPARE_EQ(completion.size(), 1);
        QCOMPARE(completion.first().first().value<QueuedDavMutationJob::Outcome>(), QueuedDavMutationJob::Outcome::Rediscover);
        QCOMPARE(submissions.size(), 1);

        auto *afterDiscovery = makeJob();
        auto freshCompletion = QSignalSpy(afterDiscovery, &QueuedDavMutationJob::completed);
        afterDiscovery->start();
        QTRY_COMPARE_EQ(freshCompletion.size(), 1);
        QCOMPARE(freshCompletion.first().first().value<QueuedDavMutationJob::Outcome>(), QueuedDavMutationJob::Outcome::Succeeded);
        QCOMPARE(submissions.size(), 2);
        QVERIFY(submissions.first() != submissions.last());
        QVERIFY(moved);
    }

    void lostReceiptRecoversByRequestIdWithoutAnotherMutation_data()
    {
        QTest::addColumn<int>("sourceStatus");
        QTest::addColumn<QueuedDavMutationJob::Outcome>("expected");
        QTest::newRow("source-removed") << 404 << QueuedDavMutationJob::Outcome::Succeeded;
        QTest::newRow("source-reappeared") << 200 << QueuedDavMutationJob::Outcome::Failed;
        QTest::newRow("source-forbidden") << 403 << QueuedDavMutationJob::Outcome::Unconfirmed;
        QTest::newRow("source-unavailable") << 503 << QueuedDavMutationJob::Outcome::Unconfirmed;
    }

    void lostReceiptRecoversByRequestIdWithoutAnotherMutation()
    {
        QFETCH(int, sourceStatus);
        QFETCH(QueuedDavMutationJob::Outcome, expected);
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        auto requests = QList<QNetworkRequest>();
        bool resumed = false;
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            requests.append(req);
            const auto verb = req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb == "OPTIONS") {
                return discoveryReply(op, req, "server");
            }
            if (op == QNetworkAccessManager::DeleteOperation || verb == "DELETE") {
                return new FakeJsonReply(op, req, nullptr, 0);
            }
            if (op == QNetworkAccessManager::HeadOperation) {
                return new FakeJsonReply(op, req, nullptr, sourceStatus);
            }
            return new FakeJsonReply(op, req, nullptr, resumed ? 200 : 404, response(u"succeeded"_s));
        });
        auto makeJob = [&] {
            return new QueuedDavMutationJob(folder.account(),
                                            "DELETE",
                                            u"/A/a1"_s,
                                            QNetworkRequest(),
                                            "00004721ocinstance",
                                            this,
                                            resumed ? std::chrono::milliseconds(1100) : std::chrono::minutes(2));
        };
        auto *first = makeJob();
        first->start();
        QTRY_COMPARE_EQ(requests.size(), 3);
        const auto id = QString::fromLatin1(requests.at(1).rawHeader(requestIdHeader));
        QVERIFY(!id.isEmpty());
        QVERIFY(requests.at(2).url().path().endsWith(u"/operation-batches/request/"_s + id));
        QCOMPARE(QUrlQuery(requests.at(2).url()).queryItemValue(u"format"_s), u"json"_s);
        first->cancel();

        resumed = true;
        auto *second = makeJob();
        auto completed = QSignalSpy(second, &QueuedDavMutationJob::completed);
        second->start();
        QTRY_COMPARE_EQ(completed.size(), 1);
        QCOMPARE(completed.first().first().value<QueuedDavMutationJob::Outcome>(), expected);
        if (expected == QueuedDavMutationJob::Outcome::Unconfirmed) {
            QVERIFY(requests.size() >= 5);
            for (auto index = 3; index < requests.size(); ++index) {
                QVERIFY(requests.at(index).rawHeader(requestIdHeader).isEmpty());
            }
        } else {
            QCOMPARE(requests.size(), 5);
        }
        QCOMPARE(requests.at(3).url(), requests.at(2).url());
        QCOMPARE(requests.last().url(), requests.at(1).url());
    }

#ifdef Q_OS_WIN
    void rollbackOnlyWhenServerConfirmsFailure_data()
    {
        QTest::addColumn<QString>("workerStatus");
        QTest::addColumn<bool>("restoreOriginalName");
        QTest::newRow("conflict") << u"conflict"_s << true;
        QTest::newRow("uncertain") << u"uncertain"_s << false;
    }

    void rollbackOnlyWhenServerConfirmsFailure()
    {
        QFETCH(QString, workerStatus);
        QFETCH(bool, restoreOriginalName);
        QueuedDavMutationJob::enableInDesktopApplication();
        FakeFolder folder(FileInfo::A12_B12_C12_S12());
        folder.account()->setUrl(QUrl(u"http://localhost/owncloud"_s));
        auto submissions = 0;
        folder.setServerOverride([&](auto op, const auto &req, QIODevice *) -> QNetworkReply * {
            const auto verb = req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray();
            if (verb == "OPTIONS") {
                return discoveryReply(op, req, "server");
            }
            if (verb == "MOVE") {
                ++submissions;
                auto *reply = new FakeJsonReply(op, req, nullptr, 202);
                reply->setRawHeader("Location", batchPath);
                return reply;
            }
            if (req.url().path() == QString::fromLatin1(batchPath)) {
                return new FakeJsonReply(op, req, nullptr, 200, response(workerStatus, u"operation_conflict"_s));
            }
            return nullptr;
        });
        folder.localModifier().rename(u"A/a1"_s, u"A/renamed"_s);
        folder.syncOnce();
        QCOMPARE(submissions, 1);
        auto local = folder.currentLocalState();
        QCOMPARE(local.find(u"A/a1"_s) != nullptr, restoreOriginalName);
        QCOMPARE(local.find(u"A/renamed"_s) != nullptr, !restoreOriginalName);
        QVERIFY(folder.currentRemoteState().find(u"A/a1"_s));
        QVERIFY(!folder.currentRemoteState().find(u"A/renamed"_s));
    }
#endif

private:
    std::unique_ptr<QTemporaryDir> _config;
};

QTEST_GUILESS_MAIN(TestQueuedDavMutation)
#include "testqueueddavmutation.moc"
