/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "owncloudlib.h"

#include <QByteArray>
#include <QtGlobal>

namespace OCC
{

/**
 * @brief Splits the data of a file being hydrated into ranges the Windows Cloud Files API accepts.
 *
 * A CF_OPERATION_TYPE_TRANSFER_DATA operation needs an offset and a length that are multiples
 * of blockSize, unless the range ends exactly at the end of the file. The data has to be
 * appended in file order, starting at offset 0.
 */
class OWNCLOUDSYNC_EXPORT CfApiTransferChunker
{
public:
    /// Alignment of transfer offsets and lengths required by the Cloud Files API.
    static constexpr qint64 blockSize = 4096;

    struct Chunk {
        qint64 offset = 0;
        QByteArray data;
    };

    explicit CfApiTransferChunker(qint64 fileSize);

    /**
     * Buffers @p data and returns the range that can be transferred now: all complete blocks,
     * or everything up to the end of the file once the last byte has arrived.
     * The returned chunk has no data when nothing can be transferred yet.
     * Data beyond the end of the file is never returned.
     */
    [[nodiscard]] Chunk append(const QByteArray &data);

    /// Whether exactly as many bytes as the file has were appended, and all of them were returned.
    [[nodiscard]] bool isComplete() const;

    [[nodiscard]] qint64 receivedSize() const;

private:
    qint64 _fileSize = 0;
    qint64 _receivedSize = 0;
    qint64 _transferredSize = 0;
    QByteArray _pendingData;
};

}
