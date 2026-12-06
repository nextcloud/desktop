/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "abstractnetworkjob.h"

#include <chrono>

namespace OCC
{

class OWNCLOUDSYNC_EXPORT QueuedDavMutationJob : public AbstractNetworkJob
{
    Q_OBJECT

public:
    enum class Outcome {
        UseLegacy,
        SynchronousResult,
        Succeeded,
        Failed,
        Unconfirmed,
        Rediscover,
    };
    Q_ENUM(Outcome)

    QueuedDavMutationJob(const AccountPtr &account,
                         const QByteArray &verb,
                         const QString &path,
                         const QNetworkRequest &mutation,
                         const QByteArray &fileId,
                         QObject *parent,
                         std::chrono::milliseconds confirmationTimeout = std::chrono::minutes(2));

    static bool enabled();
    static void enableInDesktopApplication();

    void start() override;
    void cancel();
    bool confirmJournalCommit(bool committed);
    [[nodiscard]] QString operationError() const;

Q_SIGNALS:
    void completed(Outcome outcome);

protected:
    bool finished() override;
    bool automaticRetriesEnabled() const override;

private:
    enum class Phase {
        Discovery,
        Submit,
        Poll,
        VerifyRecoveredSource,
    };

    void discover();
    void submit();
    void poll();
    void verifyRecoveredSource();
    bool retryPoll();
    bool complete(Outcome outcome);
    void clearSubmissionId();
    [[nodiscard]] QUrl validateStatusLocation(const QByteArray &location) const;

    const QByteArray _verb;
    QNetworkRequest _mutation;
    const QByteArray _fileId;
    const QString _settingsKey;
    const std::chrono::milliseconds _confirmationTimeout;
    QUrl _statusUrl;
    QByteArray _submissionId;
    QString _operationError;
    QTimer _pollTimer;
    QElapsedTimer _waitTime;
    Phase _phase = Phase::Discovery;
    bool _cancelled = false;
    bool _recoveredSubmission = false;
    bool _needSuccessAck = false;
    bool _needRediscoveryAck = false;
    bool _rediscovered = false;
};

} // namespace OCC
