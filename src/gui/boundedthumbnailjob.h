/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "networkjobs.h"
#include <QByteArray>

class QNetworkReply;

namespace OCC
{
/**
 * Thumbnail GET job that enforces a strict per-attempt response byte ceiling
 * across redirects and retries via AbstractNetworkJob::newReplyHook().
 */
class BoundedThumbnailJob : public SimpleNetworkJob
{
    Q_OBJECT
public:
    BoundedThumbnailJob(AccountPtr account, qint64 maxResponseBytes, QObject *parent = nullptr);

    [[nodiscard]] const QByteArray &responseData() const;
    [[nodiscard]] bool isOversized() const;

protected:
    void newReplyHook(QNetworkReply *reply) override;
    bool finished() override;

private:
    qint64 _maxResponseBytes = 0;
    QByteArray _responseBuffer;
    bool _oversized = false;
};
} // namespace OCC
