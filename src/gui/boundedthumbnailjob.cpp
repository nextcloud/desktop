/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "boundedthumbnailjob.h"
#include <QNetworkReply>

namespace OCC
{

BoundedThumbnailJob::BoundedThumbnailJob(AccountPtr account, qint64 maxResponseBytes, QObject *parent)
    : SimpleNetworkJob(std::move(account), parent)
    , _maxResponseBytes(qMax<qint64>(1, maxResponseBytes))
{
}

const QByteArray &BoundedThumbnailJob::responseData() const
{
    return _responseBuffer;
}

bool BoundedThumbnailJob::isOversized() const
{
    return _oversized;
}

void BoundedThumbnailJob::newReplyHook(QNetworkReply *reply)
{
    // Reset attempt state on every redirect or retry so partial bytes from an earlier
    // attempt can never leak into or bypass limits on the replacement reply.
    _responseBuffer.clear();
    _oversized = false;

    if (!reply) {
        return;
    }

    connect(reply, &QNetworkReply::metaDataChanged, this, [this, reply]() {
        if (reply != this->reply() || _oversized) {
            return;
        }
        const auto contentLengthHeader = reply->header(QNetworkRequest::ContentLengthHeader);
        if (contentLengthHeader.isValid() && contentLengthHeader.toLongLong() > _maxResponseBytes) {
            _oversized = true;
            _responseBuffer.clear();
            reply->abort();
        }
    });

    connect(reply, &QNetworkReply::readyRead, this, [this, reply]() {
        if (reply != this->reply()) {
            return;
        }
        if (_oversized) {
            reply->readAll();
            return;
        }
        const auto available = reply->bytesAvailable();
        if (available <= 0) {
            return;
        }
        if (_responseBuffer.size() + available > _maxResponseBytes) {
            _oversized = true;
            _responseBuffer.clear();
            reply->abort();
            return;
        }
        _responseBuffer.append(reply->readAll());
    });
}

bool BoundedThumbnailJob::finished()
{
    if (auto *const currentReply = reply(); currentReply && !_oversized && currentReply->bytesAvailable() > 0) {
        if (_responseBuffer.size() + currentReply->bytesAvailable() > _maxResponseBytes) {
            _oversized = true;
            _responseBuffer.clear();
        } else {
            _responseBuffer.append(currentReply->readAll());
        }
    }

    Q_EMIT finishedSignal(reply());
    return true;
}

} // namespace OCC
