/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef OCC_ARCHIVE_DEBUGARCHIVEANONYMIZER_H
#define OCC_ARCHIVE_DEBUGARCHIVEANONYMIZER_H

#include <QByteArray>
#include <QList>
#include <QString>

namespace OCC
{

class Anonymizer;

/**
 * @brief File level anonymization steps for the debug archive.
 *
 * Each file function reads a source file and writes an anonymized copy to a
 * destination, returning false on I/O failure. Seeding lives in the caller.
 * @ingroup libsync
 */
namespace DebugArchiveAnonymizer
{

/** The name of one file or folder from a sync journal, as UTF-8 bytes. */
struct JournalName {
    QByteArray name;
    bool isDirectory = false;
};

/** Seed the names, as read by JournalNameCollector, so that file and folder names in logs are replaced. */
void seedJournalNames(Anonymizer &anonymizer, const QList<JournalName> &names);

/**
 * Anonymize a log file. Handles both plain logs and gzip compressed rotated logs (.gz),
 * streaming line by line for bounded memory. The copy is gzip compressed when the destination
 * path ends in .gz, and plain text otherwise. Entries of Qt internal categories (qt.*) are left out, because
 * they print displayed text one letter per line.
 */
[[nodiscard]] bool anonymizeLogFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath);

/** Rewrite an INI config: pseudonymize values via the anonymizer and drop credential keys. */
[[nodiscard]] bool anonymizeConfigFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath);

/** Write the full real to pseudonym lookup table to a local file (kept out of the archive). */
[[nodiscard]] bool writeLookupTable(const Anonymizer &anonymizer, const QString &destinationPath);

} // namespace DebugArchiveAnonymizer

} // namespace OCC

#endif // OCC_ARCHIVE_DEBUGARCHIVEANONYMIZER_H
