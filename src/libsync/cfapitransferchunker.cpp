/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "cfapitransferchunker.h"

namespace OCC
{

CfApiTransferChunker::CfApiTransferChunker(qint64 fileSize)
    : _fileSize(fileSize)
{
}

CfApiTransferChunker::Chunk CfApiTransferChunker::append(const QByteArray &data)
{
    _receivedSize += data.size();

    const auto bufferedEnd = _transferredSize + _pendingData.size();
    _pendingData.append(data.left(qMax(_fileSize - bufferedEnd, qint64(0))));

    const auto reachesEndOfFile = _transferredSize + _pendingData.size() == _fileSize;
    const auto transferSize = reachesEndOfFile ? _pendingData.size() : _pendingData.size() - _pendingData.size() % blockSize;
    if (transferSize == 0) {
        return {};
    }

    auto chunk = Chunk{_transferredSize, _pendingData.left(transferSize)};
    _pendingData.remove(0, transferSize);
    _transferredSize += transferSize;
    return chunk;
}

bool CfApiTransferChunker::isComplete() const
{
    return _receivedSize == _fileSize;
}

qint64 CfApiTransferChunker::receivedSize() const
{
    return _receivedSize;
}

}
