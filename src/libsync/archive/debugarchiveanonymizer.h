/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef OCC_ARCHIVE_DEBUGARCHIVEANONYMIZER_H
#define OCC_ARCHIVE_DEBUGARCHIVEANONYMIZER_H

#include "owncloudlib.h"

#include <QByteArray>
#include <QList>
#include <QString>

namespace OCC
{

class Anonymizer;
class SyncJournalDb;

/**
 * @brief File level anonymization steps for the debug archive.
 *
 * Each file function reads a source file and writes an anonymized copy to a
 * destination, returning false on I/O failure. Seeding lives in the caller,
 * except for the names read from a sync journal.
 * @ingroup libsync
 */
namespace DebugArchiveAnonymizer
{

/** The name of one file or folder from a sync journal, as UTF-8 bytes. */
struct JournalName {
    QByteArray name;
    bool isDirectory = false;
};

/**
 * Read the name of every file and folder in a sync journal.
 *
 * The journal is locked while it is read, so this only copies bytes. Seed the result afterwards
 * with seedJournalNames. Returns false when the journal could not be read completely, and
 * names holds what was read until then.
 */
[[nodiscard]] OWNCLOUDSYNC_EXPORT bool readJournalNames(SyncJournalDb &journal, QList<JournalName> &names);

/** Seed the names so that file and folder names in logs are replaced. */
OWNCLOUDSYNC_EXPORT void seedJournalNames(Anonymizer &anonymizer, const QList<JournalName> &names);

/**
 * Anonymize a log file. Handles both plain logs and gzip compressed rotated logs (.gz),
 * streaming line by line for bounded memory. The copy is gzip compressed when the destination
 * path ends in .gz, and plain text otherwise.
 */
[[nodiscard]] OWNCLOUDSYNC_EXPORT bool anonymizeLogFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath);

/** Rewrite an INI config: pseudonymize values via the anonymizer and drop credential keys. */
[[nodiscard]] OWNCLOUDSYNC_EXPORT bool anonymizeConfigFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath);

/** Write the full real to pseudonym lookup table to a local file (kept out of the archive). */
[[nodiscard]] OWNCLOUDSYNC_EXPORT bool writeLookupTable(const Anonymizer &anonymizer, const QString &destinationPath);

} // namespace DebugArchiveAnonymizer

} // namespace OCC

#endif // OCC_ARCHIVE_DEBUGARCHIVEANONYMIZER_H
