/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "transientfiletracker.h"
#include "discoveryphase.h"

#include <algorithm>

namespace OCC
{

TransientFileTracker::TransientFileTracker(std::chrono::milliseconds quietPeriod, std::chrono::milliseconds editingPeriod)
    : _quietPeriod(quietPeriod)
    , _editingPeriod(std::max(quietPeriod, editingPeriod))
{
    _retryTimer.setSingleShot(true);
    _retryTimer.setTimerType(Qt::PreciseTimer);
    connect(&_retryTimer, &QTimer::timeout, this, &TransientFileTracker::retryRequested);
}

QStringList TransientFileTracker::beginSync()
{
    _retryTimer.stop();
    for (auto &file : _files) {
        file.seen = false;
    }
    return _files.keys();
}

bool TransientFileTracker::shouldDefer(const QString &relativePath, const LocalInfo &file, bool hasDocumentLock)
{
    if (!file.isTemporary && file.name.contains(u'.')) {
        return false;
    }

    const auto previous = _files.constFind(relativePath);
    const auto sameFile = previous != _files.cend() && previous->inode == file.inode;
    const auto editing = file.isTemporary || hasDocumentLock;
    if (!sameFile && !editing && file.creationTime > 0) {
        // Existing extensionless files in an initial scan need no observation period.
        const auto created = std::chrono::system_clock::from_time_t(file.creationTime);
        if (std::chrono::system_clock::now() - created >= _editingPeriod) {
            return false;
        }
    }

    const auto now = Clock::now();
    const auto stable = sameFile && previous->size == file.size && previous->modtime == file.modtime;
    const auto unchangedSince = stable ? previous->unchangedSince : now;
    const auto retryAt = unchangedSince + (editing ? _editingPeriod : _quietPeriod);
    if (now >= retryAt) {
        _files.remove(relativePath);
        return false;
    }
    _files.insert(relativePath, Observation{file.inode, file.size, file.modtime, unchangedSince, retryAt, true});
    return true;
}

void TransientFileTracker::finishSync(bool success, bool singleItem)
{
    if (success && !singleItem) {
        // A replacement may have been renamed, removed or matched with a server entry.
        _files.removeIf([](auto entry) {
            return !entry->seen;
        });
    }
    if (_files.isEmpty()) {
        return;
    }

    const auto earliest = std::ranges::min_element(_files, {}, &Observation::retryAt);
    const auto remaining = std::chrono::ceil<std::chrono::milliseconds>(earliest->retryAt - Clock::now());
    const auto minimumDelay = success ? std::chrono::milliseconds::zero() : _editingPeriod;
    _retryTimer.start(std::max(remaining, minimumDelay));
}

} // namespace OCC
