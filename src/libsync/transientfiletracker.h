/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "owncloudlib.h"

#include <QHash>
#include <QObject>
#include <QStringList>
#include <QTimer>

#include <chrono>
#include <ctime>

namespace OCC
{

struct LocalInfo;

/** Tracks possible save intermediates across discovery runs for one sync folder. */
class OWNCLOUDSYNC_EXPORT TransientFileTracker : public QObject
{
    Q_OBJECT

public:
    explicit TransientFileTracker(std::chrono::milliseconds quietPeriod = std::chrono::seconds(15),
                                  std::chrono::milliseconds editingPeriod = std::chrono::seconds(30));

    /** Also rediscover deferred paths when the watcher reported no changes. */
    [[nodiscard]] QStringList beginSync();
    [[nodiscard]] bool shouldDefer(const QString &relativePath, const LocalInfo &file, bool hasDocumentLock);
    void finishSync(bool success, bool singleItem);

Q_SIGNALS:
    void retryRequested();

private:
    using Clock = std::chrono::steady_clock;

    struct Observation {
        quint64 inode;
        qint64 size;
        time_t modtime;
        Clock::time_point unchangedSince;
        Clock::time_point retryAt;
        bool seen;
    };

    const std::chrono::milliseconds _quietPeriod;
    const std::chrono::milliseconds _editingPeriod;
    QHash<QString, Observation> _files;
    QTimer _retryTimer;
};

} // namespace OCC
