/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "shareextensioninbox.h"

#include "shareextensionrequest.h"

#include "account.h"
#include "accountstate.h"
#include "capabilities.h"
#include "common/syncjournalfilerecord.h"
#include "folder.h"
#include "folderman.h"
#include "sharemanager.h"
#include "theme.h"

#include <QClipboard>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLoggingCategory>
#include <QSaveFile>
#include <QScopeGuard>

#include <algorithm>
#include <memory>

using namespace Qt::StringLiterals;

namespace OCC::Mac
{

Q_LOGGING_CATEGORY(lcShareExtensionInbox, "nextcloud.gui.macshareextensioninbox", QtInfoMsg)

namespace
{

/// A name for @p fileName that does not exist yet in @p directory: "report (2).pdf" etc.
QString availableFileName(const QDir &directory, const QString &fileName)
{
    const QFileInfo info(fileName);
    const auto baseName = info.completeBaseName();
    const auto suffix = info.suffix();

    auto candidate = fileName;
    for (auto number = 2; QFileInfo::exists(directory.filePath(candidate)); ++number) {
        candidate = suffix.isEmpty() ? u"%1 (%2)"_s.arg(baseName).arg(number) : u"%1 (%2).%3"_s.arg(baseName).arg(number).arg(suffix);
    }
    return candidate;
}

bool canCreateLink(const AccountPtr &account)
{
    const auto capabilities = account->capabilities();
    return capabilities.sharePublicLink() && !capabilities.sharePublicLinkEnforcePassword();
}

}

ShareExtensionInbox::ShareExtensionInbox(const QString &location, QObject *parent)
    : QObject(parent)
    , _location(location)
{
    connect(&_watcher, &QFileSystemWatcher::directoryChanged, this, &ShareExtensionInbox::processRequests);
    connect(FolderMan::instance(), &FolderMan::folderListChanged, this, &ShareExtensionInbox::writeTargets);
}

void ShareExtensionInbox::start()
{
    const auto requestsPath = QDir(_location).filePath(QString::fromLatin1(requestsDirectoryName));
    if (!QDir().mkpath(requestsPath)) {
        qCWarning(lcShareExtensionInbox) << "Cannot create the share extension inbox" << requestsPath;
        return;
    }

    writeTargets();
    _watcher.addPath(requestsPath);
    processRequests();
}

void ShareExtensionInbox::writeTargets()
{
    QJsonArray targets;
    for (const auto folder : FolderMan::instance()->map()) {
        const auto accountState = folder->accountState();
        if (!accountState) {
            continue;
        }

        // Capabilities arrive after the account connects, which decides whether links work.
        connect(accountState, &AccountState::stateChanged, this, &ShareExtensionInbox::writeTargets, Qt::UniqueConnection);

        const auto account = accountState->account();
        targets.append(QJsonObject{
            {u"id"_s, folder->alias()},
            {u"account"_s, account->displayName()},
            {u"folder"_s, folder->shortGuiLocalPath()},
            {u"remotePath"_s, folder->remotePath()},
            {u"canCreateLink"_s, canCreateLink(account)},
        });
    }

    QSaveFile file(QDir(_location).filePath(QString::fromLatin1(targetsFileName)));
    if (!file.open(QIODevice::WriteOnly)) {
        qCWarning(lcShareExtensionInbox) << "Cannot write share extension targets" << file.fileName() << file.errorString();
        return;
    }
    const QJsonObject document{
        {u"version"_s, targetsFormatVersion},
        {u"targets"_s, targets},
    };
    file.write(QJsonDocument(document).toJson(QJsonDocument::Compact));
    if (!file.commit()) {
        qCWarning(lcShareExtensionInbox) << "Cannot write share extension targets" << file.fileName() << file.errorString();
    }
}

void ShareExtensionInbox::processRequests()
{
    const QDir requests(QDir(_location).filePath(QString::fromLatin1(requestsDirectoryName)));
    const auto entries = requests.entryInfoList(QDir::Dirs | QDir::NoDotAndDotDot | QDir::NoSymLinks, QDir::Time | QDir::Reversed);
    for (const auto &entry : entries) {
        processRequest(entry.absoluteFilePath());
    }
}

void ShareExtensionInbox::processRequest(const QString &requestDirectory)
{
    QString error;
    const auto request = ShareExtensionRequest::fromDirectory(requestDirectory, &error);
    const auto removeRequest = qScopeGuard([&requestDirectory] {
        QDir(requestDirectory).removeRecursively();
    });

    if (!request) {
        qCWarning(lcShareExtensionInbox) << "Ignoring invalid share extension request" << requestDirectory << error;
        notify(tr("The shared files could not be read."));
        return;
    }

    const auto folder = FolderMan::instance()->folder(request->targetFolderAlias);
    if (!folder) {
        qCWarning(lcShareExtensionInbox) << "Share extension request for unknown folder" << request->targetFolderAlias;
        notify(tr("The destination folder of the shared files is no longer set up."));
        return;
    }

    const QDir source(QDir(requestDirectory).filePath(QString::fromLatin1(ShareExtensionRequest::filesDirectoryName)));
    const QDir destination(folder->path());
    QStringList placedFileNames;
    for (const auto &fileName : request->fileNames) {
        const auto targetName = availableFileName(destination, fileName);
        if (!QFile::rename(source.filePath(fileName), destination.filePath(targetName))) {
            qCWarning(lcShareExtensionInbox) << "Cannot move shared file" << fileName << "into" << destination.path();
            //: %1 is a file name, %2 the local path of a sync folder, e.g. "~/Nextcloud"
            notify(tr("\"%1\" could not be added to \"%2\".").arg(fileName, folder->shortGuiLocalPath()));
            continue;
        }
        folder->schedulePathForLocalDiscovery(targetName);
        placedFileNames.append(targetName);
    }

    if (placedFileNames.isEmpty()) {
        return;
    }

    qCInfo(lcShareExtensionInbox) << "Added" << placedFileNames.size() << "shared files to" << folder->alias();
    folder->scheduleThisFolderSoon();

    if (!request->copyLink) {
        //: %1 is the local path of a sync folder, e.g. "~/Nextcloud"
        notify(tr("%n file(s) will be uploaded to \"%1\".", nullptr, placedFileNames.size()).arg(folder->shortGuiLocalPath()));
        return;
    }

    connect(folder, &Folder::syncFinished, this, &ShareExtensionInbox::slotFolderSyncFinished, Qt::UniqueConnection);
    _pendingLinks.append({folder, placedFileNames});
}

void ShareExtensionInbox::slotFolderSyncFinished(const SyncResult &)
{
    const auto folder = qobject_cast<Folder *>(sender());
    if (!folder) {
        return;
    }

    for (auto it = _pendingLinks.begin(); it != _pendingLinks.end();) {
        if (!it->folder) {
            it = _pendingLinks.erase(it);
            continue;
        }
        if (it->folder != folder) {
            ++it;
            continue;
        }

        const auto uploaded = std::all_of(it->fileNames.cbegin(), it->fileNames.cend(), [folder](const QString &fileName) {
            SyncJournalFileRecord record;
            return folder->journalDb()->getFileRecord(fileName, &record) && record.isValid();
        });

        if (uploaded) {
            createLinks(folder->accountState()->account(), folder->remotePathTrailingSlash(), it->fileNames);
        } else if (--it->remainingSyncs > 0) {
            ++it;
            continue;
        } else {
            qCWarning(lcShareExtensionInbox) << "Shared files were not uploaded, not creating links" << it->fileNames;
            //: %1 is a list of file names, e.g. "report.pdf, photo.jpg"
            notify(tr("No share link was created because \"%1\" has not been uploaded yet.").arg(it->fileNames.join(", "_L1)));
        }
        it = _pendingLinks.erase(it);
    }
}

void ShareExtensionInbox::createLinks(const AccountPtr &account, const QString &remotePathTrailingSlash, const QStringList &fileNames)
{
    // Links are collected in the order of the files and copied together once all replies are in.
    auto links = std::make_shared<QStringList>(fileNames.size());
    auto remaining = std::make_shared<qsizetype>(fileNames.size());

    const auto finishOne = [this, links, remaining] {
        if (--*remaining > 0) {
            return;
        }
        links->removeAll(QString());
        if (links->isEmpty()) {
            return;
        }
        QGuiApplication::clipboard()->setText(links->join(u'\n'));
        notify(tr("%n share link(s) copied to the clipboard.", nullptr, links->size()));
    };

    for (qsizetype index = 0; index < fileNames.size(); ++index) {
        const auto fileName = fileNames.at(index);
        auto shareManager = new ShareManager(account, this);

        connect(shareManager, &ShareManager::linkShareCreated, this, [links, index, shareManager, finishOne](const QSharedPointer<LinkShare> &share) {
            (*links)[index] = share->getLink().toString();
            shareManager->deleteLater();
            finishOne();
        });

        const auto fail = [this, fileName, shareManager, finishOne](const QString &message) {
            qCWarning(lcShareExtensionInbox) << "Cannot create a share link for" << fileName << message;
            //: %1 is a file name, %2 the error message from the server
            notify(tr("Could not create a share link for \"%1\": %2").arg(fileName, message));
            shareManager->deleteLater();
            finishOne();
        };
        connect(shareManager, &ShareManager::linkShareRequiresPassword, this, fail);
        connect(shareManager, &ShareManager::serverError, this, [fail](int, const QString &message) {
            fail(message);
        });

        shareManager->createLinkShare(remotePathTrailingSlash + fileName, QString(), QString());
    }
}

void ShareExtensionInbox::notify(const QString &message)
{
    Q_EMIT notificationRequested(Theme::instance()->appNameGUI(), message);
}

}
