/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "config.h"

#include <sys/inotify.h>

#include "folder.h"
#include "folderwatcher_linux.h"

#include <QObject>
#include <QStringList>
#include <array>
#include <cerrno>
#include <cstring>
#include <limits.h>

namespace OCC {

FolderWatcherPrivate::FolderWatcherPrivate(FolderWatcher *p, const QString &path)
    : QObject()
    , _parent(p)
    , _folder(path)
{
    _fd = inotify_init();
    if (_fd != -1) {
        _socket.reset(new QSocketNotifier(_fd, QSocketNotifier::Read));
        connect(_socket.data(), &QSocketNotifier::activated, this, &FolderWatcherPrivate::slotReceivedNotification);
    } else {
        qCWarning(lcFolderWatcher) << "notify_init() failed: " << strerror(errno);
    }

    QMetaObject::invokeMethod(this, "slotAddFolderRecursive", Q_ARG(QString, path));
}

FolderWatcherPrivate::~FolderWatcherPrivate() = default;

// attention: result list passed by reference!
bool FolderWatcherPrivate::findFoldersBelow(const QDir &dir, QStringList &fullList)
{
    bool ok = true;
    if (!(dir.exists() && dir.isReadable())) {
        qCDebug(lcFolderWatcher) << "Non existing path coming in: " << dir.absolutePath();
        ok = false;
    } else {
        QStringList nameFilter;
        nameFilter << QLatin1String("*");
        QDir::Filters filter = QDir::Dirs | QDir::NoDotAndDotDot | QDir::NoSymLinks | QDir::Hidden;
        const QStringList paths = dir.entryList(nameFilter, filter);

        QStringList::const_iterator constIterator;
        for (constIterator = paths.constBegin(); constIterator != paths.constEnd();
             ++constIterator) {
            const QString fullPath(dir.path() + QLatin1String("/") + (*constIterator));
            if (_parent && _parent->folderIsExcluded(fullPath)) {
                qCDebug(lcFolderWatcher) << "* Not walking excluded folder" << fullPath;
                continue;
            }
            fullList.append(fullPath);
            ok = findFoldersBelow(QDir(fullPath), fullList);
        }
    }

    return ok;
}

void FolderWatcherPrivate::inotifyRegisterPath(const QString &path)
{
    if (path.isEmpty()) {
        return;
    }

    int wd = inotify_add_watch(_fd, path.toUtf8().constData(),
        IN_CLOSE_WRITE | IN_ATTRIB | IN_MOVE | IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF | IN_UNMOUNT | IN_ONLYDIR);
    if (wd > -1) {
        _watchToPath.insert(wd, path);
        _pathToWatch.insert(path, wd);
    } else {
        // If we're running out of memory or inotify watches, become
        // unreliable.
        if (_parent->_isReliable && (errno == ENOMEM || errno == ENOSPC)) {
            _parent->_isReliable = false;
            Q_EMIT _parent->becameUnreliable(
                tr("This problem usually happens when the inotify watches are exhausted. "
                   "Check the FAQ for details."));
        }
    }
}

void FolderWatcherPrivate::slotAddFolderRecursive(const QString &path)
{
    if (_pathToWatch.contains(path) || _parent->folderIsExcluded(path)) {
        return;
    }

    int subdirs = 0;
    qCDebug(lcFolderWatcher) << "(+) Watcher:" << path;

    QDir inPath(path);
    inotifyRegisterPath(inPath.absolutePath());

    QStringList allSubfolders;
    if (!findFoldersBelow(QDir(path), allSubfolders)) {
        qCWarning(lcFolderWatcher) << "Could not traverse all sub folders";
    }
    QStringListIterator subfoldersIt(allSubfolders);
    while (subfoldersIt.hasNext()) {
        QString subfolder = subfoldersIt.next();
        QDir folder(subfolder);
        if (folder.exists() && !_pathToWatch.contains(folder.absolutePath())) {
            subdirs++;
            if (_parent->pathIsIgnored(subfolder)) {
                qCDebug(lcFolderWatcher) << "* Not adding" << folder.path();
                continue;
            }
            inotifyRegisterPath(folder.absolutePath());
        } else {
            qCDebug(lcFolderWatcher) << "    `-> discarded:" << folder.path();
        }
    }

    if (subdirs > 0) {
        qCDebug(lcFolderWatcher) << "    `-> and" << subdirs << "subdirectories";
    }
}

void FolderWatcherPrivate::slotReceivedNotification(int fd)
{
    constexpr auto bufferSize = 2048;
    static_assert(bufferSize >= sizeof(inotify_event) + NAME_MAX + 1);
    std::array<char, bufferSize> buffer{};
    auto length = ssize_t{};
    do {
        length = read(fd, buffer.data(), buffer.size());
    } while (length < 0 && errno == EINTR);
    if (length < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        return;
    }
    if (length <= 0) {
        qCWarning(lcFolderWatcher) << "Cannot read inotify events:" << (length == 0 ? "empty read" : strerror(errno));
        Q_EMIT _parent->lostChanges();
        return;
    }

    auto pending = QByteArrayView(buffer.data(), length);
    while (!pending.isEmpty()) {
        if (!processNextEvent(pending)) {
            Q_EMIT _parent->lostChanges();
            return;
        }
    }
}

bool FolderWatcherPrivate::processNextEvent(QByteArrayView &pending)
{
    inotify_event event{};
    if (pending.size() < static_cast<qsizetype>(sizeof(event))) {
        qCWarning(lcFolderWatcher) << "Incomplete inotify event header";
        return false;
    }
    std::memcpy(&event, pending.data(), sizeof(event));
    pending = pending.sliced(sizeof(event));

    if (event.mask & IN_Q_OVERFLOW) {
        qCWarning(lcFolderWatcher) << "The inotify event queue overflowed; triggering a full local discovery";
        return false;
    }
    if (event.len > pending.size()) {
        qCWarning(lcFolderWatcher) << "Incomplete inotify event name";
        return false;
    }
    const auto name = pending.first(event.len);
    pending = pending.sliced(event.len);
    if (name.isEmpty() || event.wd < 0) {
        return true;
    }
    const auto nameLength = name.indexOf('\0');
    if (nameLength < 0) {
        qCWarning(lcFolderWatcher) << "Unterminated inotify event name";
        return false;
    }
    const auto fileName = name.first(nameLength).toByteArray();
    // Filter out journal changes - redundant with filtering in
    // FolderWatcher::pathIsIgnored.
    if (fileName.startsWith("._sync_") || fileName.startsWith(".csync_journal.db") || fileName.startsWith(".sync_")) {
        return true;
    }
    const auto watchPathIt = _watchToPath.constFind(event.wd);
    if (watchPathIt == _watchToPath.cend()) {
        qCDebug(lcFolderWatcher) << "Ignoring event for unknown watch descriptor" << event.wd << fileName;
        return true;
    }

    const auto path = *watchPathIt + '/' + fileName;
    _parent->changeDetected(path);

    if (const auto fileInfo = QFileInfo{path};
        (event.mask & (IN_MOVED_TO | IN_CREATE)) && fileInfo.isDir() && !fileInfo.isSymLink() && !_parent->pathIsIgnored(path)) {
        slotAddFolderRecursive(path);
    }
    if (event.mask & (IN_MOVED_FROM | IN_DELETE)) {
        removeFoldersBelow(path);
    }
    return true;
}

void FolderWatcherPrivate::removeFoldersBelow(const QString &path)
{
    auto it = _pathToWatch.find(path);
    if (it == _pathToWatch.end()) {
        return;
    }

    QString pathSlash = path + '/';

    // Remove the entry and all subentries
    while (it != _pathToWatch.end()) {
        auto itPath = it.key();
        if (!itPath.startsWith(path)) {
            break;
        }
        if (itPath != path && !itPath.startsWith(pathSlash)) {
            // order is 'foo', 'foo bar', 'foo/bar'
            ++it;
            continue;
        }

        auto wid = it.value();
        inotify_rm_watch(_fd, wid);
        _watchToPath.remove(wid);
        it = _pathToWatch.erase(it);
        qCDebug(lcFolderWatcher) << "Removed watch for" << itPath;
    }
}

} // ns mirall
