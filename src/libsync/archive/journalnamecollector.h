/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef OCC_ARCHIVE_JOURNALNAMECOLLECTOR_H
#define OCC_ARCHIVE_JOURNALNAMECOLLECTOR_H

#include "archive/debugarchiveanonymizer.h"
#include "owncloudlib.h"

#include <QList>
#include <QObject>
#include <QPointer>

#include <chrono>
#include <deque>

namespace OCC
{

class SyncJournalDb;

/**
 * @brief Collects the file and folder names of sync journals in short slices on the calling thread.
 *
 * Each slice reads whole directories until its time budget is used and then returns to the event loop.
 * The thread stays responsive and a journal is never locked for long. A journal that is deleted between
 * two slices is skipped, which is safe because the deleting code runs on this same thread.
 * A directory is never split, so one directory with a huge number of entries is read in a single slice.
 * @ingroup libsync
 */
class OWNCLOUDSYNC_EXPORT JournalNameCollector : public QObject
{
    Q_OBJECT

public:
    static constexpr std::chrono::milliseconds defaultSliceBudget{10};

    explicit JournalNameCollector(QList<QPointer<SyncJournalDb>> journals,
                                  std::chrono::milliseconds sliceBudget = defaultSliceBudget,
                                  QObject *parent = nullptr);

    /** Starts reading. The first slice runs from the event loop, so finished() is never emitted from inside this call. */
    void start();

    /** The names read so far, complete once finished() was emitted. */
    [[nodiscard]] const QList<DebugArchiveAnonymizer::JournalName> &names() const;

    /** False when a journal was deleted or could not be read, so the names are incomplete. */
    [[nodiscard]] bool isComplete() const;

    [[nodiscard]] qsizetype sliceCount() const;

Q_SIGNALS:
    void finished();

private:
    void readSlice();
    [[nodiscard]] bool advanceToNextJournal();
    void readNextDirectory();

    QList<QPointer<SyncJournalDb>> _journals;
    std::chrono::milliseconds _sliceBudget;
    qsizetype _journalIndex = -1;
    std::deque<QByteArray> _pendingDirectories; // paths relative to the sync root, of the current journal
    QList<DebugArchiveAnonymizer::JournalName> _names;
    bool _isComplete = true;
    qsizetype _sliceCount = 0;
};

} // namespace OCC

#endif // OCC_ARCHIVE_JOURNALNAMECOLLECTOR_H
