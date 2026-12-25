/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "archive/journalnamecollector.h"

#include "common/syncjournaldb.h"
#include "common/syncjournalfilerecord.h"

#include <QElapsedTimer>
#include <QTimer>

namespace OCC
{

JournalNameCollector::JournalNameCollector(QList<QPointer<SyncJournalDb>> journals, const std::chrono::milliseconds sliceBudget, QObject *parent)
    : QObject(parent)
    , _journals(std::move(journals))
    , _sliceBudget(sliceBudget)
{
}

void JournalNameCollector::start()
{
    QTimer::singleShot(0, this, &JournalNameCollector::readSlice);
}

const QList<DebugArchiveAnonymizer::JournalName> &JournalNameCollector::names() const
{
    return _names;
}

bool JournalNameCollector::isComplete() const
{
    return _isComplete;
}

qsizetype JournalNameCollector::sliceCount() const
{
    return _sliceCount;
}

void JournalNameCollector::readSlice()
{
    ++_sliceCount;

    QElapsedTimer sliceTimer;
    sliceTimer.start();
    do {
        if (_pendingDirectories.empty() && !advanceToNextJournal()) {
            Q_EMIT finished();
            return;
        }
        readNextDirectory();
    } while (std::chrono::nanoseconds(sliceTimer.nsecsElapsed()) < _sliceBudget);

    QTimer::singleShot(0, this, &JournalNameCollector::readSlice);
}

bool JournalNameCollector::advanceToNextJournal()
{
    ++_journalIndex;
    if (_journalIndex >= _journals.size()) {
        return false;
    }
    _pendingDirectories.assign(1, QByteArray());
    return true;
}

void JournalNameCollector::readNextDirectory()
{
    const auto directory = _pendingDirectories.front();
    _pendingDirectories.pop_front();

    const auto journal = _journals.at(_journalIndex);
    if (!journal) {
        _isComplete = false;
        _pendingDirectories.clear();
        return;
    }

    const auto listed = journal->listFilesInPath(directory, [this](const SyncJournalFileRecord &record) {
        const auto separatorIndex = record._path.lastIndexOf('/');
        _names.append({record._path.mid(separatorIndex + 1), record.isDirectory()});
        if (record.isDirectory()) {
            _pendingDirectories.push_back(record._path);
        }
    });
    if (!listed) {
        _isComplete = false;
    }
}

} // namespace OCC
