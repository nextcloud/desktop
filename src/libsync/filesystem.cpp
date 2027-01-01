/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "filesystem.h"

#include "common/utility.h"
#include "csync.h"
#include "vio/csync_vio_local.h"
#include "std/c_time.h"

#include <QFile>
#include <QFileInfo>
#include <QDir>
#include <QDirIterator>
#include <QCoreApplication>
#include <QRegularExpression>

#include <array>
#include <map>
#include <optional>
#include <ranges>
#include <string_view>
#include <vector>

#ifdef Q_OS_WIN
#include <securitybaseapi.h>
#include <aclapi.h>
#include <sddl.h>
#else
#include <cerrno>
#include <fcntl.h>
#include <unistd.h>
#endif

namespace
{
constexpr std::array<const char *, 2> lockFilePatterns = {{".~lock.", "~$"}};
constexpr std::array<std::string_view, 8> officeFileExtensions = {"doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "odp"};

// AutoCAD creates .dwl (plain text) and .dwl2 (XML) lock files when a .dwg drawing
// is opened. Both share the document's base name — only the extension differs — so
// the guarded document is resolved by replacing the lock extension with .dwg.
// Both lock files are deleted when the drawing is closed.
constexpr std::array<const char *, 2> autoCADLockFileExtensions = {"dwl", "dwl2"};
constexpr std::string_view autoCADDocumentExtension = "dwg";

// Returns true if the path's suffix is an AutoCAD lock file extension (.dwl/.dwl2).
bool isAutoCADLockFileExtension(const QString &path)
{
    const auto suffix = QFileInfo{path}.suffix().toLower().toStdString();
    return std::ranges::any_of(autoCADLockFileExtensions, [&suffix](const auto ext) { return ext == suffix; });
}

// Resolve the document guarded by an AutoCAD lock file. The lock file shares the
// document's base name, so the document path is derived by replacing the extension
// with .dwg. Returns std::nullopt if the lock file is not an AutoCAD lock file
// or the guarded document does not exist.
std::optional<QString> autoCADLockFileTargetFilePath(const QString &lockFilePath)
{
    const QFileInfo lockFileInfo{lockFilePath};
    const auto baseName = lockFileInfo.completeBaseName();
    if (baseName.isEmpty()) {
        return std::nullopt;
    }
    const auto dir = lockFileInfo.dir();
    const auto candidatePath = dir.absoluteFilePath(baseName + QLatin1Char('.') + QString::fromStdString(std::string(autoCADDocumentExtension)));
    return QFileInfo::exists(candidatePath) ? std::make_optional(candidatePath) : std::nullopt;
}

// Returns true if a sibling AutoCAD lock file for the same base name still exists
// on disk. AutoCAD creates .dwl and .dwl2 as a pair; the document must only be
// unlocked when both are gone.
bool autoCADSiblingLockFileExists(const QString &lockFilePath)
{
    const QFileInfo lockFileInfo{lockFilePath};
    const auto baseName = lockFileInfo.completeBaseName();
    if (baseName.isEmpty()) {
        return false;
    }
    const auto deletedExt = lockFileInfo.suffix().toLower().toStdString();
    const auto dir = lockFileInfo.dir();
    return std::ranges::any_of(autoCADLockFileExtensions, [&](const auto ext) {
        return ext != deletedExt && QFileInfo::exists(dir.absoluteFilePath(baseName + QLatin1Char('.') + QString::fromStdString(ext)));
    });
}

// Unlike Office (`~$…`) and LibreOffice (`.~lock.…#`) lock files, Adobe lock file
// names do not encode the guarded document's own extension, only its base name.
// The guarded document has to be located among the lock file's siblings.
// - `idlk`: InDesign documents (`indd`) and InCopy stories (`icml`).
// - `prlock`: Premiere Pro projects (`prproj`).
static const std::map<std::string_view, std::vector<std::string_view>> adobeLockFileDocumentExtensions = {
    {"idlk", {"indd", "icml"}},
    {"prlock", {"prproj"}},
};

bool isAdobeLockFileExtension(const QString &path)
{
    const auto suffix = QFileInfo{path}.suffix().toLower().toStdString();
    return adobeLockFileDocumentExtensions.contains(suffix);
}

// Returns the candidate document extensions guarded by the given Adobe lock file
// extension (lowercased, without the dot), in lookup order. Returns std::nullopt
// if the extension is not a recognised Adobe lock file extension.
std::optional<QList<QString>> adobeDocumentExtensionsFor(const QString &lockExtension)
{
    const auto lockExt = lockExtension.toStdString();
    const auto it = adobeLockFileDocumentExtensions.find(lockExt);
    if (it == adobeLockFileDocumentExtensions.cend()) {
        return std::nullopt;
    }
    QList<QString> result;
    result.reserve(static_cast<int>(it->second.size()));
    for (const auto &documentExtension : it->second) {
        result.append(QString::fromStdString(std::string(documentExtension)));
    }
    return result;
}

// Parses the document base name embedded in an Adobe lock file name.
//   - InDesign / InCopy (.idlk): `Test` is extracted from `~Test~0kjyv(.idlk`.
//   - Premiere Pro (.prlock): `Test` is extracted from `Test.prlock`.
// Adobe lock file names drop the guarded document's own extension, so only the
// base name can be recovered here. Returns std::nullopt if \a lockExtension is
// not a recognised Adobe lock file extension, or if \a lockFileName does not
// match the naming pattern expected for it.
std::optional<QString> adobeLockFileDocumentBaseName(const QString &lockFileName, const QString &lockExtension)
{
    static const QRegularExpression idlkPattern(QStringLiteral(R"(^~(?<base>.+)~[^~]*\(\.idlk$)"),
                                                QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression prlockPattern(QStringLiteral(R"(^(?<base>.+)\.prlock$)"),
                                                 QRegularExpression::CaseInsensitiveOption);

    const auto pattern = lockExtension == QLatin1String("idlk")    ? &idlkPattern
        : lockExtension == QLatin1String("prlock") ? &prlockPattern
                                                   : nullptr;
    if (!pattern) {
        return std::nullopt;
    }

    const auto match = pattern->match(lockFileName);
    if (!match.hasMatch()) {
        return std::nullopt;
    }
    return match.captured(QStringLiteral("base"));
}

// Resolve the document guarded by an Adobe lock file by matching a sibling file
// in the same directory by base name and expected document extension. Returns
// the guarded document's absolute file path, or an empty string if no matching
// document is found.
std::optional<QString> adobeLockFileTargetFilePath(const QString &lockFilePath)
{
    const QFileInfo lockFileInfo{lockFilePath};
    const auto lockExtension = QFileInfo{lockFileInfo.fileName()}.suffix().toLower();
    const auto documentExtensions = adobeDocumentExtensionsFor(lockExtension);
    if (!documentExtensions || documentExtensions->isEmpty()) {
        return std::nullopt;
    }

    const auto baseName = adobeLockFileDocumentBaseName(lockFileInfo.fileName(), lockExtension);
    if (!baseName || baseName->isEmpty()) {
        return std::nullopt;
    }

    const QDir dir = lockFileInfo.dir();
    for (const auto &documentExtension : *documentExtensions) {
        const auto candidatePath = dir.absoluteFilePath(*baseName + QLatin1Char('.') + documentExtension);
        if (QFileInfo::exists(candidatePath)) {
            return candidatePath;
        }
    }
    return std::nullopt;
}

// Affinity by Canva creates `~lock~` suffix lock files (e.g., Screenshot.af~lock~)
// when a document is opened. The guarded document name is recovered by stripping
// the trailing `~lock~` suffix.
constexpr std::string_view affinityLockFileSuffix = "~lock~";

constexpr std::array<std::string_view, 4> affinityDocumentExtensions = {"afphoto", "afdesign", "afpub", "af"};

bool isAffinityLockFile(const QString &path)
{
    return path.endsWith(QStringLiteral("~lock~"));
}

// iterates through the dirPath to find the matching fileName
QString findMatchingUnlockedFileInDir(const QString &dirPath, const QString &lockFileName)
{
    QString foundFilePath;
    const QDir dir(dirPath);
    const auto entryList = dir.entryInfoList(QDir::Files);
    for (const auto &candidateUnlockedFileInfo : entryList) {
        const auto candidateUnlockFileName = candidateUnlockedFileInfo.fileName();
        const auto lockFilePatternFoundIt = std::find_if(std::cbegin(lockFilePatterns), std::cend(lockFilePatterns), [&candidateUnlockFileName](std::string_view pattern) {
            return candidateUnlockFileName.contains(QString::fromStdString(std::string(pattern)));
        });
        if (lockFilePatternFoundIt != std::cend(lockFilePatterns)) {
            continue;
        }
        if (candidateUnlockFileName.contains(lockFileName)) {
            foundFilePath = candidateUnlockedFileInfo.absoluteFilePath();
            break;
        }
    }
    return foundFilePath;
}
}

namespace OCC {
    
QString FileSystem::filePathLockFilePatternMatch(const QString &path)
{
    qCDebug(OCC::lcFileSystem) << "Checking if it is a lock file:" << path;

    const auto pathSplit = path.split(QLatin1Char('/'), Qt::SkipEmptyParts);
    if (pathSplit.isEmpty()) {
        return {};
    }

    // Office / LibreOffice lock files are identified by a filename prefix.
    for (const auto &lockFilePattern : lockFilePatterns) {
        if (pathSplit.last().startsWith(lockFilePattern)) {
            qCDebug(OCC::lcFileSystem) << "Found a lock file with prefix:" << lockFilePattern << "in path:" << path;
            return lockFilePattern;
        }
    }

    // Affinity lock files are identified by the `~lock~` suffix.
    if (isAffinityLockFile(pathSplit.last())) {
        qCDebug(OCC::lcFileSystem) << "Found an Affinity lock file with suffix ~lock~ in path:" << path;
        return QString::fromStdString(std::string(affinityLockFileSuffix));
    }

    // AutoCAD lock files (.dwl / .dwl2) are identified by extension, not prefix.
    if (isAutoCADLockFileExtension(pathSplit.last())) {
        const auto suffix = QFileInfo{pathSplit.last()}.suffix().toLower();
        qCDebug(OCC::lcFileSystem) << "Found an AutoCAD lock file with extension:" << suffix << "in path:" << path;
        return QStringLiteral(".") + suffix;
    }

    // Adobe lock files (.idlk / .prlock) are identified by extension, not prefix.
    const auto suffix = QFileInfo{pathSplit.last()}.suffix().toLower().toStdString();
    if (adobeLockFileDocumentExtensions.contains(suffix)) {
        const QString pattern = QStringLiteral(".") + QString::fromStdString(suffix);
        qCDebug(OCC::lcFileSystem) << "Found an Adobe lock file with extension:" << pattern << "in path:" << path;
        return pattern;
    }

    return {};
}

bool FileSystem::isMatchingOfficeFileExtension(const QString &path)
{
    const auto pathSplit = path.split(QLatin1Char('.'));
    const auto extension = pathSplit.size() > 1 ? pathSplit.last().toStdString() : std::string{};
    return std::find(std::cbegin(officeFileExtensions), std::cend(officeFileExtensions), extension) != std::cend(officeFileExtensions);
}

bool FileSystem::isMatchingAutoCADDocumentExtension(const QString &path)
{
    return QFileInfo{path}.suffix().toLower().toStdString() == autoCADDocumentExtension;
}

bool FileSystem::isMatchingAdobeDocumentExtension(const QString &path)
{
    const auto pathSplit = path.split(QLatin1Char('.'));
    const auto extension = pathSplit.size() > 1 ? pathSplit.last().toLower().toStdString() : std::string{};
    return std::ranges::any_of(adobeLockFileDocumentExtensions, [&extension](const auto &entry) {
        return std::ranges::any_of(entry.second, [&extension](const auto &documentExtension) { return documentExtension == extension; });
    });
}

bool FileSystem::isMatchingAffinityDocumentExtension(const QString &path)
{
    const auto extension = QFileInfo{path}.suffix().toLower().toStdString();
    return std::ranges::any_of(affinityDocumentExtensions, [&extension](const auto &ext) { return ext == extension; });
}

FileSystem::FileLockingInfo FileSystem::lockFileTargetFilePath(const QString &lockFilePath, const QString &lockFileNamePattern)
{
    FileLockingInfo result;

    // Affinity lock files use a `~lock~` suffix (e.g., Screenshot.afphoto~lock~).
    // Strip the suffix to recover the guarded document path.
    if (isAffinityLockFile(lockFilePath)) {
        const QFileInfo lockFileInfo{lockFilePath};
        auto documentName = lockFileInfo.fileName();
        documentName.chop(affinityLockFileSuffix.length());
        if (!documentName.isEmpty()) {
            result.path = lockFileInfo.dir().absoluteFilePath(documentName);
            if (QFile::exists(result.path)) {
                result.type = lockFileInfo.exists() ? FileLockingInfo::Type::Locked : FileLockingInfo::Type::Unlocked;
            } else {
                result.path.clear();
            }
        }
        return result;
    }

    // AutoCAD lock files (.dwl / .dwl2) share the document's base name, so the
    // guarded document is resolved by replacing the extension with .dwg.
    // AutoCAD creates .dwl and .dwl2 as a pair — only report Unlocked when both
    // are gone; if a sibling lock file still exists, leave the type as Unset so
    // the watcher does not prematurely unlock the document.
    if (isAutoCADLockFileExtension(lockFilePath)) {
        const auto targetPath = autoCADLockFileTargetFilePath(lockFilePath);
        if (targetPath) {
            result.path = *targetPath;
            if (QFile::exists(lockFilePath)) {
                result.type = FileLockingInfo::Type::Locked;
            } else if (!autoCADSiblingLockFileExists(lockFilePath)) {
                result.type = FileLockingInfo::Type::Unlocked;
            }
        }
        return result;
    }

    // Adobe lock files (.idlk / .prlock) are resolved by sibling lookup — the lock
    // file name carries only the document base name, not its extension.
    if (isAdobeLockFileExtension(lockFilePath)) {
        const auto adobeResolvedPath = adobeLockFileTargetFilePath(lockFilePath);
        if (adobeResolvedPath) {
            result.path = *adobeResolvedPath;
            if (!result.path.isEmpty()) {
                result.type = QFile::exists(lockFilePath) ? FileLockingInfo::Type::Locked : FileLockingInfo::Type::Unlocked;
            }
        }
        return result;
    }

    if (lockFileNamePattern.isEmpty()) {
        return result;
    }

    const auto lockFilePathWithoutPrefix = QString(lockFilePath).replace(lockFileNamePattern, QStringLiteral(""));
    auto lockFilePathWithoutPrefixSplit = lockFilePathWithoutPrefix.split(QLatin1Char('.'));

    if (lockFilePathWithoutPrefixSplit.size() < 2) {
        return result;
    }

    auto extensionSanitized = lockFilePathWithoutPrefixSplit.takeLast().toStdString();
    // remove possible non-alphabetical characters at the end of the extension
    extensionSanitized.erase(std::remove_if(extensionSanitized.begin(),
                                            extensionSanitized.end(),
                                            [](const auto &ch) {
                                                return !std::isalnum(ch);
                                            }),
                             extensionSanitized.end());

    lockFilePathWithoutPrefixSplit.push_back(QString::fromStdString(extensionSanitized));
    const auto lockFilePathWithoutPrefixNew = lockFilePathWithoutPrefixSplit.join(QLatin1Char('.'));

    qCDebug(lcFileSystem) << "Assumed locked/unlocked file path" << lockFilePathWithoutPrefixNew << "Going to try to find matching file";
    auto splitFilePath = lockFilePathWithoutPrefixNew.split(QLatin1Char('/'));
    if (splitFilePath.size() > 1) {
        const auto lockFileNameWithoutPrefix = splitFilePath.takeLast();
        // some software will modify lock file name such that it does not correspond to original file (removing some symbols from the name, so we will
        // search for a matching file
        result.path = findMatchingUnlockedFileInDir(splitFilePath.join(QLatin1Char('/')), lockFileNameWithoutPrefix);
    }

    if (result.path.isEmpty() || !QFile::exists(result.path)) {
        result.path.clear();
        return result;
    }
    result.type = QFile::exists(lockFilePath) ? FileLockingInfo::Type::Locked : FileLockingInfo::Type::Unlocked;
    return result;
}

QStringList FileSystem::findAllLockFilesInDir(const QString &dirPath)
{
    QStringList results;
    const QDir dir(dirPath);
    const auto entryList = dir.entryInfoList(QDir::Files | QDir::Hidden | QDir::NoDotAndDotDot);
    for (const auto &candidateLockFile : entryList) {
        const auto filePath = candidateLockFile.filePath();
        const auto isLockFile = !filePathLockFilePatternMatch(filePath).isEmpty();
        if (isLockFile) {
            results.push_back(filePath);
        }
    }

    return results;
}

bool FileSystem::fileEquals(const QString &fn1, const QString &fn2)
{
    // compare two files with given filename and return true if they have the same content
    QFile f1(fn1);
    QFile f2(fn2);
    if (!f1.open(QIODevice::ReadOnly) || !f2.open(QIODevice::ReadOnly)) {
        qCWarning(lcFileSystem) << "fileEquals: Failed to open " << fn1 << "or" << fn2;
        return false;
    }

    if (getSize(fn1) != getSize(fn2)) {
        return false;
    }

    const int BufferSize = 16 * 1024;
    QByteArray buffer1(BufferSize, 0);
    QByteArray buffer2(BufferSize, 0);
    // the files have the same size, compare all of it
    while(!f1.atEnd()){
        f1.read(buffer1.data(), BufferSize);
        f2.read(buffer2.data(), BufferSize);
        if (buffer1 != buffer2) {
            return false;
        }
    };
    return true;
}

time_t FileSystem::getModTime(const QString &filename)
{
    csync_file_stat_t stat;
    time_t result = -1;
    if (csync_vio_local_stat(filename, &stat, true) != -1 && (stat.modtime != 0)) {
        result = stat.modtime;
    } else {
        result = Utility::qDateTimeToTime_t(QFileInfo(filename).lastModified());
        qCWarning(lcFileSystem) << "Could not get modification time for" << filename
                                << "with csync, using QFileInfo:" << result;
    }
    return result;
}

bool FileSystem::setModTime(const QString &filename, time_t modTime)
{
    if (FileSystem::isSymLink(filename)) {
        qCWarning(lcFileSystem) << "Do not set mtime through a symlink" << filename;
        return false;
    }

#ifdef Q_OS_WINDOWS
    // the access denied ACEs also prevents us from changing the modtime -> make it writable if needed
    FilePermissionsRestore restore(filename, FileSystem::FolderPermissions::ReadWrite);
#endif

    int rc = c_utimes(filename, modTime);
    if (rc != 0) {
        qCWarning(lcFileSystem) << "Error setting mtime for" << filename
                                << "failed: rc" << rc << ", errno:" << errno;
        return false;
    }
    return true;
}

bool FileSystem::fileChanged(const QString &fileName,
    qint64 previousSize,
    time_t previousMtime)
{
    return getSize(fileName) != previousSize
        || getModTime(fileName) != previousMtime;
}

bool FileSystem::verifyFileUnchanged(const QString &fileName,
                                     qint64 previousSize,
                                     time_t previousMtime)
{
    const auto actualSize = getSize(fileName);
    const auto actualMtime = getModTime(fileName);
    if ((actualSize != previousSize && actualMtime > 0) || (actualMtime != previousMtime && previousMtime > 0 && actualMtime > 0)) {
        qCInfo(lcFileSystem) << "File" << fileName << "has changed:"
                             << "size: " << previousSize << "<->" << actualSize
                             << ", mtime: " << previousMtime << "<->" << actualMtime;
        return false;
    }
    return true;
}

#ifdef Q_OS_WIN
static qint64 getSizeWithCsync(const QString &filename)
{
    qint64 result = 0;
    csync_file_stat_t stat;
    if (csync_vio_local_stat(filename, &stat, true) != -1) {
        result = stat.size;
    } else {
        qCWarning(lcFileSystem) << "Could not get size for" << filename << "with csync" << Utility::formatWinError(errno);
    }
    return result;
}
#endif

qint64 FileSystem::getSize(const QString &filename)
{
#ifdef Q_OS_WIN
    if (isLnkFile(filename)) {
        // Qt handles .lnk as symlink... https://doc.qt.io/qt-5/qfileinfo.html#details
        return getSizeWithCsync(filename);
    }
#endif
    return QFileInfo(filename).size();
}

// Code inspired from Qt5's QDir::removeRecursively
bool FileSystem::removeRecursively(const QString &path,
                                   const std::function<void(const QString &path, bool isDir)> &onDeleted,
                                   QStringList *errors,
                                   const std::function<void(const QString &path, bool isDir)> &onError,
                                   const std::function<bool (const QString &, QString*)> &customDeleteFunction)
{
    const auto removeEntry = [&](const QString &entryPath) {
        const auto parentPermissionsHandler =
            FileSystem::FilePermissionsRestore{QFileInfo{entryPath}.dir().absolutePath(), FileSystem::FolderPermissions::ReadWrite};
        QString removeError;
        const auto removed = customDeleteFunction ? customDeleteFunction(entryPath, &removeError) : FileSystem::remove(entryPath, &removeError);
        if (removed) {
            if (onDeleted) {
                onDeleted(entryPath, false);
            }
            return true;
        }
        if (errors) {
            errors->append(QCoreApplication::translate("FileSystem", "Error removing \"%1\": %2").arg(QDir::toNativeSeparators(entryPath), removeError));
        }
        if (onError) {
            onError(entryPath, false);
        }
        qCWarning(lcFileSystem) << "Error removing " << entryPath << ':' << removeError;
        return false;
    };

    if (FileSystem::isSymLink(path)) {
        return removeEntry(path);
    }

    if (!FileSystem::setFolderPermissions(path, FileSystem::FolderPermissions::ReadWrite)) {
        if (onError) {
            onError(path, true);
        }
    }

    bool allRemoved = true;
    QDirIterator di(path, QDir::AllEntries | QDir::Hidden | QDir::System | QDir::NoDotAndDotDot);

    while (di.hasNext()) {
        di.next();
        const auto isDir = FileSystem::isDir(di.filePath()) && !FileSystem::isSymLink(di.filePath());
        const auto removeOk =
            isDir ? removeRecursively(joinPath(path, di.fileName()), onDeleted, errors, onError, customDeleteFunction) : removeEntry(di.filePath());
        if (!removeOk) {
            allRemoved = false;
        }
    }
    if (allRemoved) {
        const auto fileInfo = QFileInfo{path};
        const auto parentFolderPath = fileInfo.dir().absolutePath();
        const auto parentPermissionsHandler = FileSystem::FilePermissionsRestore{parentFolderPath, FileSystem::FolderPermissions::ReadWrite};
        FileSystem::setFolderPermissions(path, FileSystem::FolderPermissions::ReadWrite);
        auto folderDeleteError = QString{};

        try {
#ifdef Q_OS_WIN
            // std::filesystem::remove does not handle paths greater than MAX_PATH, but it seems to be fine with the prefixed UNC paths ...
            const auto fspath = std::filesystem::path{FileSystem::longWinPath(fileInfo.filePath()).toStdWString()};
#else
            const auto fspath = std::filesystem::path{fileInfo.filePath().toStdWString()};
#endif
            if (!std::filesystem::remove(fspath)) {
                qCWarning(lcFileSystem()) << "File is already deleted" << fileInfo.filePath();
            }
        }
        catch (const std::filesystem::filesystem_error &e)
        {
            folderDeleteError = QString::fromLatin1(e.what());
            qCWarning(lcFileSystem()) << e.what() << fileInfo.filePath();
            allRemoved = false;
        }
        catch (...)
        {
            folderDeleteError = QObject::tr("Error deleting the file");
            qCWarning(lcFileSystem()) << "Error deleting the file" << fileInfo.filePath();
            allRemoved = false;
        }

        if (allRemoved) {
            if (onDeleted) {
                onDeleted(path, true);
            }
        } else {
            if (errors) {
                errors->append(QCoreApplication::translate("FileSystem", "Could not remove folder \"%1\"")
                                   .arg(QDir::toNativeSeparators(path)));
            }
            if (onError) {
                onError(di.filePath(), false);
            }
            qCWarning(lcFileSystem) << "Error removing folder" << path << folderDeleteError;
        }
    }
    return allRemoved;
}

bool FileSystem::getInode(const QString &filename, quint64 *inode)
{
    csync_file_stat_t fs;
    if (csync_vio_local_stat(filename, &fs, true) == 0) {
        *inode = fs.inode;
        return true;
    }
    return false;
}

bool FileSystem::setFolderPermissions(const QString &path,
                                      FileSystem::FolderPermissions permissions,
                                      bool * const permissionsChanged) noexcept
{
    bool permissionsDidChange = false;

    if (permissionsChanged) {
        *permissionsChanged = false;
    }

    if (FileSystem::isSymLink(path)) {
        qCWarning(lcFileSystem) << "Do not change permissions through a symlink" << path;
        return false;
    }

#ifdef Q_OS_WIN
    // current read-only folder ACL needs to be removed from files also when making a folder read-write
    // we currently have a too limited set of authorization for files when applying the restrictive ACL for folders on the child files
    // Explorer uses the read-only attribute to mark customized folders, keep it unless the folder was actually read-only
    if (permissions == FileSystem::FolderPermissions::ReadOnly || isFolderReadOnly(path.toStdWString())) {
        setFileReadOnly(path, permissions == FileSystem::FolderPermissions::ReadOnly);
    }
    setAclPermission(path, permissions);

    permissionsDidChange = true;
#else
    const auto stdStrPath = path.toStdWString();

    try
    {
        static constexpr auto writePerms = std::filesystem::perms::owner_write | std::filesystem::perms::group_write | std::filesystem::perms::others_write;

        const auto currentPermissions = std::filesystem::status(stdStrPath).permissions();
        qCDebug(lcFileSystem()).nospace() << "current permissions path=" << path << " perms=" << Qt::showbase << Qt::oct << static_cast<int>(currentPermissions);

        switch (permissions) {
        case OCC::FileSystem::FolderPermissions::ReadOnly: {
            qCDebug(lcFileSystem()).nospace() << "ensuring folder is read only path=" << path;

            if ((currentPermissions & writePerms) != std::filesystem::perms::none) {
                qCDebug(lcFileSystem()).nospace() << "removing owner/group/others write permissions path=" << path;
                std::filesystem::permissions(stdStrPath, writePerms, std::filesystem::perm_options::remove);
                permissionsDidChange = true;
            }

            break;
        }
        case OCC::FileSystem::FolderPermissions::ReadWrite: {
            qCDebug(lcFileSystem()).nospace() << "ensuring folder is read/writable path=" << path;

            if ((currentPermissions & std::filesystem::perms::others_write) != std::filesystem::perms::none) {
                qCDebug(lcFileSystem()).nospace() << "removing others write permissions path=" << path;
                std::filesystem::permissions(stdStrPath, std::filesystem::perms::others_write, std::filesystem::perm_options::remove);
                permissionsDidChange = true;
            }

            if ((currentPermissions & std::filesystem::perms::owner_write) == std::filesystem::perms::none) {
                qCDebug(lcFileSystem()).nospace() << "adding owner write permissions path=" << path;
                std::filesystem::permissions(stdStrPath, std::filesystem::perms::owner_write, std::filesystem::perm_options::add);
                permissionsDidChange = true;
            }

            break;
        }
        }
    }
    catch (const std::filesystem::filesystem_error &e)
    {
        qCWarning(lcFileSystem()) << "exception when modifying folder permissions" << e.what() << "- path1:" << e.path1().c_str() << "- path2:" << e.path2().c_str();
        return false;
    }
    catch (const std::system_error &e)
    {
        qCWarning(lcFileSystem()) << "exception when modifying folder permissions" << e.what() << "- path:" << stdStrPath;
        return false;
    }
    catch (...)
    {
        qCWarning(lcFileSystem()) << "exception when modifying folder permissions -  path:" << stdStrPath;
        return false;
    }

    if (permissionsDidChange) {
        try {
            const auto newPermissions = std::filesystem::status(stdStrPath).permissions();
            qCDebug(lcFileSystem()).nospace() << "updated permissions path=" << path << " perms=" << Qt::showbase << Qt::oct << static_cast<int>(newPermissions);
        }
        catch (const std::filesystem::filesystem_error &e)
        {
            qCWarning(lcFileSystem()) << "exception when querying folder permissions" << e.what() << "- path1:" << e.path1().c_str() << "- path2:" << e.path2().c_str();
            return false;
        }
        catch (const std::system_error &e)
        {
            qCWarning(lcFileSystem()) << "exception when querying folder permissions" << e.what() << "- path:" << stdStrPath;
            return false;
        }
        catch (...)
        {
            qCWarning(lcFileSystem()) << "exception when querying folder permissions -  path:" << stdStrPath;
            return false;
        }
    }
#endif

    if (permissionsChanged) {
        *permissionsChanged = permissionsDidChange;
    }

    return true;
}

bool FileSystem::isFolderReadOnly(const std::filesystem::path &path) noexcept
{
#ifdef Q_OS_WIN
    Utility::UniqueHandle fileHandle;
    constexpr SECURITY_INFORMATION securityInfo = DACL_SECURITY_INFORMATION | READ_CONTROL;
    PACL resultDacl = nullptr;
    Utility::UniqueLocalFree<PSECURITY_DESCRIPTOR> securityDescriptor;

    const auto longPath = longWinPath(QString::fromStdWString(path.wstring()));
    const auto rawLongPath = reinterpret_cast<const wchar_t *>(longPath.utf16());
    qCDebug(lcFileSystem()).nospace() << "Checking whether folder is read only, path=" << longPath;

    // CreateFileW is known to work with long paths in the \\?\ variant
    constexpr DWORD desiredAccess = READ_CONTROL;
    constexpr DWORD shareMode = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    constexpr DWORD creationDisposition = OPEN_EXISTING;
    constexpr DWORD flagsAndAttributes = FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_OPEN_NO_RECALL;
    fileHandle.reset(CreateFileW(rawLongPath, desiredAccess, shareMode, nullptr, creationDisposition, flagsAndAttributes, nullptr));

    if (fileHandle.get() == INVALID_HANDLE_VALUE) {
        const auto lastError = GetLastError();
        qCWarning(lcFileSystem).nospace() << "CreateFileW failed, path=" << longPath << " errorMessage=" << Utility::formatWinError(lastError);
        return false;
    }

    {
        PSECURITY_DESCRIPTOR securityDescriptorUnmanaged = nullptr;
        if (const auto lastError = GetSecurityInfo(fileHandle.get(), SE_FILE_OBJECT, securityInfo, nullptr, nullptr, &resultDacl, nullptr, &securityDescriptorUnmanaged); lastError != ERROR_SUCCESS) {
            qCWarning(lcFileSystem).nospace() << "GetSecurityInfo failed, path=" << longPath << " errorMessage=" << Utility::formatWinError(lastError);
            return false;
        }
        securityDescriptor.reset(securityDescriptorUnmanaged);
    }

    if (!resultDacl) {
        qCWarning(lcFileSystem).nospace() << "failed to retrieve DACL needed to figure out whether a folder is read-only, path=" << longPath;
        return false;
    }

    ACL_SIZE_INFORMATION aclSize;
    if (!GetAclInformation(resultDacl, &aclSize, sizeof(aclSize), AclSizeInformation)) {
        const auto lastError = GetLastError();
        qCWarning(lcFileSystem).nospace() << "GetAclInformation failed, path=" << longPath << " errorMessage=" << Utility::formatWinError(lastError);
        return false;
    }

    for (int i = 0; i < aclSize.AceCount; ++i) {
        void *currentAce = nullptr;
        if (!GetAce(resultDacl, i, &currentAce)) {
            qCWarning(lcFileSystem).nospace() << "GetAce failed, path=" << longPath << " errorMessage=" << Utility::formatWinError(GetLastError());
            return false;
        }

        const auto currentAceHeader = reinterpret_cast<PACE_HEADER>(currentAce);

        if ((ACCESS_DENIED_ACE_TYPE == (currentAceHeader->AceType & ACCESS_DENIED_ACE_TYPE))) {
            qCInfo(lcFileSystem()).nospace() << "Detected access denied ACL: assuming read-only, path=" << longPath;
            return true;
        }
    }

    return false;
#else
    try
    {
        const auto folderStatus = std::filesystem::status(path);
        const auto folderPermissions = folderStatus.permissions();
        return (folderPermissions & std::filesystem::perms::owner_write) != std::filesystem::perms::owner_write;
    }
    catch (const std::filesystem::filesystem_error &e)
    {
        qCWarning(lcFileSystem()) << "exception when checking folder permissions" << e.what() << "- path1:" << e.path1().c_str() << "- path2:" << e.path2().c_str();
        return false;
    }
    catch (const std::system_error &e)
    {
        qCWarning(lcFileSystem()) << "exception when checking folder permissions" << e.what() << "- path:" << path.string();
        return false;
    }
    catch (...)
    {
        qCWarning(lcFileSystem()) << "exception when checking folder permissions -  path:" << path.string();
        return false;
    }
#endif
}

FileSystem::FilePermissionsRestore::FilePermissionsRestore(const QString &path, FolderPermissions temporaryPermissions)
    : _path(path)
{
    try
    {
        const auto &stdStrPath = _path.toStdWString();
        const auto fsPath = std::filesystem::path{stdStrPath};
        _initialPermissions = FileSystem::isFolderReadOnly(fsPath) ? OCC::FileSystem::FolderPermissions::ReadOnly : OCC::FileSystem::FolderPermissions::ReadWrite;
        if (_initialPermissions != temporaryPermissions) {
            FileSystem::setFolderPermissions(_path, temporaryPermissions);
            _rollbackNeeded = true;
        }
    }
    catch (const std::filesystem::filesystem_error &e)
    {
        qCWarning(lcFileSystem()) << "exception when modifying folder permissions" << e.what() << "- path1:" << e.path1().c_str() << "- path2:" << e.path2().c_str();
    }
    catch (const std::system_error &e)
    {
        qCWarning(lcFileSystem()) << "exception when modifying folder permissions" << e.what() << "- path:" << path;
    }
    catch (...)
    {
        qCWarning(lcFileSystem()) << "exception when modifying folder permissions -  path:" << path;
    }
}

FileSystem::FilePermissionsRestore::~FilePermissionsRestore()
{
    if (_rollbackNeeded) {
        FileSystem::setFolderPermissions(_path, _initialPermissions);
    }
}

bool FileSystem::uncheckedRenameReplace(const QString &originFileName, const QString &destinationFileName, QString *errorString)
{
#ifndef Q_OS_WIN
    bool success = false;
    QFile orig(originFileName);
    // We want a rename that also overwrites.  QFile::rename does not overwrite.
    // Qt 5.1 has QSaveFile::renameOverwrite we could use.
    // ### FIXME
    success = true;
    bool destExists = fileExists(destinationFileName);
    if (destExists && !QFile::remove(destinationFileName)) {
        *errorString = orig.errorString();
        qCWarning(lcFileSystem) << "Target file could not be removed.";
        success = false;
    }
    if (success) {
        success = orig.rename(destinationFileName);
    }
    if (!success) {
        *errorString = orig.errorString();
        qCWarning(lcFileSystem) << "Renaming temp file to final failed: " << *errorString;
        return false;
    }
#else //Q_OS_WIN
    const auto originFileInfo = QFileInfo{originFileName};
    const auto originParentFolderPath = originFileInfo.dir().absolutePath();
    FilePermissionsRestore renameEnabler{originParentFolderPath, FileSystem::FolderPermissions::ReadWrite};
    // You can not overwrite a read-only file on windows.
    if (!isWritable(destinationFileName)) {
        setFileReadOnly(destinationFileName, false);
    }

    BOOL ok = 0;
    QString orig = longWinPath(originFileName);
    QString dest = longWinPath(destinationFileName);

    ok = MoveFileEx((wchar_t *)orig.utf16(),
                    (wchar_t *)dest.utf16(),
                    MOVEFILE_REPLACE_EXISTING + MOVEFILE_COPY_ALLOWED + MOVEFILE_WRITE_THROUGH);
    if (!ok) {
        *errorString = Utility::formatWinError(GetLastError());
        qCWarning(lcFileSystem) << "Renaming temp file to final failed: " << *errorString;
        return false;
    }
#endif
    return true;
}

#ifndef Q_OS_WIN
namespace
{
bool syncPathToDisk(const QString &path, QString *const errorString)
{
    const auto fd = ::open(QFile::encodeName(path).constData(), O_RDONLY | O_CLOEXEC);
    if (fd == -1) {
        *errorString = qt_error_string(errno);
        return false;
    }
    const auto synced = ::fsync(fd) == 0;
    if (!synced) {
        *errorString = qt_error_string(errno);
    }
    ::close(fd);
    return synced;
}
}
#endif

bool FileSystem::flushFileToDisk(const QString &fileName, QString *const errorString)
{
#ifdef Q_OS_WIN
    // FlushFileBuffers needs a handle with write access.
    const auto longPath = longWinPath(fileName);
    const Utility::UniqueHandle fileHandle{CreateFileW(reinterpret_cast<const wchar_t *>(longPath.utf16()),
                                                       GENERIC_WRITE,
                                                       FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                                       nullptr,
                                                       OPEN_EXISTING,
                                                       FILE_ATTRIBUTE_NORMAL,
                                                       nullptr)};
    if (fileHandle.get() == INVALID_HANDLE_VALUE || !FlushFileBuffers(fileHandle.get())) {
        *errorString = Utility::formatWinError(GetLastError());
        return false;
    }
    return true;
#else
    return syncPathToDisk(fileName, errorString);
#endif
}

bool FileSystem::flushFolderToDisk(const QString &folderPath, QString *const errorString)
{
#ifdef Q_OS_WIN
    Q_UNUSED(folderPath)
    Q_UNUSED(errorString)
    return true;
#else
    return syncPathToDisk(folderPath, errorString);
#endif
}

time_t FileSystem::fileTimeToTime_t(std::filesystem::file_time_type fileTime)
{
#ifdef HAS_CLOCK_CAST
    return std::chrono::system_clock::to_time_t(std::chrono::clock_cast<std::chrono::system_clock>(fileTime));
#else
    const auto systemTime = std::chrono::time_point_cast<std::chrono::system_clock::duration>(std::chrono::file_clock::to_sys(fileTime));
    return std::chrono::system_clock::to_time_t(systemTime);
#endif
}

std::filesystem::file_time_type FileSystem::time_tToFileTime(time_t fileTime)
{
#ifdef HAS_CLOCK_CAST
    return std::chrono::clock_cast<std::chrono::file_clock>(std::chrono::system_clock::from_time_t(fileTime));
#else
    return std::chrono::file_clock::from_sys(std::chrono::system_clock::from_time_t(fileTime));
#endif
}

bool FileSystem::setModTime(const std::filesystem::path &filename, time_t modTime)
{
    if (const auto path = FileSystem::fromFilesystemPath(filename); FileSystem::isSymLink(path)) {
        qCWarning(lcFileSystem) << "Do not set mtime through a symlink" << path;
        return false;
    }

#ifdef Q_OS_WINDOWS
    // the access denied ACEs also prevents us from changing the modtime -> make it writable if needed
    FilePermissionsRestore restore(QString::fromStdWString(filename.wstring()), FileSystem::FolderPermissions::ReadWrite);
#endif

    std::error_code rc;
    std::filesystem::last_write_time(filename, time_tToFileTime(modTime), rc);
    if (rc) {
        qCWarning(lcFileSystem) << u"Error setting mtime for" << filename.string() << u"failed: rc" << rc.value() << u", error message:" << rc.message();
        Q_ASSERT(!rc);
        return false;
    }
    return true;
}

} // namespace OCC
