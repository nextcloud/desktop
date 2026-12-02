/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "debugarchive.h"

#include "common/syncjournaldb.h"
#include "configfile.h"
#include "folder.h"
#include "folderman.h"
#include "logger.h"
#include "theme.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "macOS/fileproviderutils.h"
#endif

#ifdef Q_OS_MACOS
#include "macOS/macsandboxfilepicker.h"
#endif

#include <KZip>

#include <QCoreApplication>
#include <QDebug>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QMessageBox>
#include <QPointer>
#include <QStandardPaths>
#include <QStringList>
#include <QVector>

#include <algorithm>
#include <iterator>
#include <utility>

using namespace Qt::StringLiterals;

namespace {
struct ZipEntry {
    QString localFilename;
    QString zipFilename;
};

ZipEntry fileInfoToZipEntry(const QFileInfo &info)
{
    return {
        info.absoluteFilePath(),
        info.fileName()
    };
}

ZipEntry fileInfoToLogZipEntry(const QFileInfo &info)
{
    auto entry = fileInfoToZipEntry(info);
    entry.zipFilename.prepend(QStringLiteral("logs/"));
    return entry;
}

QVector<ZipEntry> syncFolderToDatabaseZipEntry(OCC::Folder *f)
{
    QVector<ZipEntry> result;

    const auto journalPath = f->journalDb()->databaseFilePath();
    const auto journalInfo = QFileInfo(journalPath);
    const auto walJournalInfo = QFileInfo(journalPath + "-wal");
    const auto shmJournalInfo = QFileInfo(journalPath + "-shm");

    result += fileInfoToZipEntry(journalInfo);
    if (walJournalInfo.exists()) {
        result += fileInfoToZipEntry(walJournalInfo);
    }
    if (shmJournalInfo.exists()) {
        result += fileInfoToZipEntry(shmJournalInfo);
    }

    return result;
}

QVector<ZipEntry> createDebugArchiveFileList()
{
    auto list = QVector<ZipEntry>();
    OCC::ConfigFile cfg;

    list.append(fileInfoToZipEntry(QFileInfo(cfg.configFile())));

    const auto logger = OCC::Logger::instance();

    if (!logger->logDir().isEmpty()) {
        QDir dir(logger->logDir());
        const auto infoList = dir.entryInfoList(QDir::Files);
        std::transform(std::cbegin(infoList), std::cend(infoList),
                       std::back_inserter(list),
                       fileInfoToLogZipEntry);
    } else if (!logger->logFile().isEmpty()) {
        list.append(fileInfoToZipEntry(QFileInfo(logger->logFile())));
    }

    const auto folders = OCC::FolderMan::instance()->map().values();
    std::for_each(std::cbegin(folders), std::cend(folders),
                  [&list] (auto &folderIt) {
                      const auto &newEntries = syncFolderToDatabaseZipEntry(folderIt);
                      std::copy(std::cbegin(newEntries), std::cend(newEntries), std::back_inserter(list));
                  });

    return list;
}

bool writeDebugArchive(const QString &filename)
{
    auto entries = createDebugArchiveFileList();
    const auto destination = QFileInfo(filename).canonicalFilePath();
    entries.removeIf([&destination](const ZipEntry &entry) {
        return !destination.isEmpty() && QFileInfo(entry.localFilename).canonicalFilePath() == destination;
    });

    QFile archiveFile(filename);
    KZip zip(&archiveFile);

    if (!zip.open(QIODevice::WriteOnly)) {
        qWarning() << "Failed to open debug archive for writing:" << filename << "because of error:" << zip.errorString();

        QMessageBox::critical(
            nullptr,
            QObject::tr("Failed to create debug archive"),
            QObject::tr("Could not create debug archive in selected location!"),
            QMessageBox::Ok
        );

        return false;
    }

    for (const auto &entry : entries) {
        zip.addLocalFile(entry.localFilename, entry.zipFilename);
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    qDebug() << "Trying to add file provider domain database and log files...";
    const auto fileProviderDomainsSupportDirectory = OCC::Mac::FileProviderUtils::fileProviderDomainsSupportDirectory();

    if (fileProviderDomainsSupportDirectory.exists()) {
        QDirIterator it(fileProviderDomainsSupportDirectory.path(),
                        QStringList() << "*.jsonl" << "*.sqlite" << "*.sqlite-wal" << "*.realm" << "*.realm.import-failed",
                        QDir::Files | QDir::NoDotAndDotDot,
                        QDirIterator::Subdirectories);

        while (it.hasNext()) {
            const auto filePath = it.next();
            const auto relativePath = fileProviderDomainsSupportDirectory.relativeFilePath(filePath);
            const auto zipPath = QStringLiteral("File Provider Domains/%1").arg(relativePath);

            zip.addLocalFile(filePath, zipPath);
            qDebug() << "Added file from" << filePath;
        }
    } else {
        qWarning() << "file provider domain container log directory not found at" << fileProviderDomainsSupportDirectory.path();
    }
#endif

    const auto clientParameters = QCoreApplication::arguments().join(' ').toUtf8();
    zip.prepareWriting("_client_parameters.txt", {}, {}, clientParameters.size());
    zip.writeData(clientParameters, clientParameters.size());
    zip.finishWriting(clientParameters.size());

    const auto buildInfo = QString(OCC::Theme::instance()->aboutInfo() + "\n\n" + OCC::Theme::instance()->aboutDetails()).toUtf8();
    zip.prepareWriting("_client_buildinfo.txt", {}, {}, buildInfo.size());
    zip.writeData(buildInfo, buildInfo.size());
    zip.finishWriting(buildInfo.size());

    if (!zip.close() || archiveFile.error() != QFileDevice::NoError) {
        qWarning() << "Failed to write debug archive:" << filename << "because of error:" << zip.errorString() << archiveFile.errorString();
        archiveFile.remove();
        QMessageBox::critical(nullptr,
                              QObject::tr("Failed to create debug archive"),
                              QObject::tr("Could not create debug archive in selected location!"),
                              QMessageBox::Ok);
        return false;
    }

    return true;
}

} // namespace

namespace OCC {

void pickDebugArchiveLocation(QWidget *parent, std::function<void(const QString &)> completion)
{
    const auto caption = QCoreApplication::translate("AdvancedSettings", "Create Debug Archive");
    const auto directory = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);

#ifdef Q_OS_MACOS
    Mac::SandboxFilePicker::selectFileToSave(parent->window()->windowHandle(), caption, directory, u"zip"_s, std::move(completion));
#else
    completion(QFileDialog::getSaveFileName(parent, caption, directory, QCoreApplication::translate("AdvancedSettings", "Zip Archives") + u" (*.zip)"_s));
#endif
}

void createDebugArchive(QWidget *parent, DebugArchiveLocationPicker pickLocation)
{
    const QPointer<QWidget> parentGuard(parent);
    pickLocation([parentGuard](const QString &destination) {
        if (!parentGuard || destination.isEmpty() || !writeDebugArchive(destination)) {
            return;
        }

        QMessageBox::information(parentGuard,
                                 QCoreApplication::translate("AdvancedSettings", "Debug Archive Created"),
                                 QCoreApplication::translate("AdvancedSettings", "Redact information deemed sensitive before sharing! Debug archive created at %1").arg(destination));
    });
}

} // namespace OCC
