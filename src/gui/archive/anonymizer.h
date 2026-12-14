/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef OCC_ARCHIVE_ANONYMIZER_H
#define OCC_ARCHIVE_ANONYMIZER_H

#include <QByteArray>
#include <QHash>
#include <QMap>
#include <QSet>
#include <QString>

#include <array>
#include <bitset>
#include <utility>
#include <vector>

namespace OCC
{

/**
 * @brief Builds and applies a consistent real to pseudonym mapping for debug archives.
 *
 * The same input always outputs the same pseudonym within one instance, so tokens
 * line up across logs, config and the sync database. Pure string transforms plus
 * map lookup, no I/O. The caller seeds known sensitive values before scanning.
 * @ingroup libsync
 */
class Anonymizer
{
public:
    Anonymizer() = default;

    /** Register a known username or display name. */
    void seedUser(const QString &user);

    /** Register a known server URL or host. */
    void seedServer(const QString &url);

    /** Register the application name, including a white label brand that could identify the customer. */
    void seedApplicationName(const QString &name);

    /** Register a known local or remote path (e.g. a sync root). */
    void seedPath(const QString &path);

    /**
     * Register the name of one file or folder, e.g. a path segment from the sync journal.
     * It is only replaced between path delimiters or non word characters, so ordinary log words stay intact.
     */
    void seedName(const QString &name, bool isDirectory);

    /** Never anonymize this exact value (e.g. a version number that looks like an IP address, or a client file name). */
    void protect(const QString &value);

    /**
     * Replace every seeded literal, plus any IP address, in a chunk of text.
     * Intended to be called per log line so large logs stream in bounded memory.
     */
    [[nodiscard]] QString anonymizeText(const QString &text);

    /** Map a filesystem path per segment, keeping the final extension. */
    [[nodiscard]] QString anonymizePath(const QString &path);

    /** Full real to pseudonym table for the sidecar, sorted by real value. */
    [[nodiscard]] QMap<QString, QString> mapping() const;

private:
    enum class Category {
        User,
        Server,
        Application,
        Ip,
        Directory,
        File,
        Email,
    };

    // Ordered from the loosest to the strictest rule, so std::min keeps the looser one.
    enum class EdgeRule {
        Anywhere, // matches anywhere, used for seeded users, servers and paths
        NonWord, // neighbours must not be letters, digits or underscores
        Delimiter, // both neighbours are separators, quotes or an edge, or one is a separator and neither is a word character
    };

    struct NameNode {
        std::vector<std::pair<char16_t, int>> children; // sorted by character, values index into _nodes
        QString token; // empty unless a literal ends at this node
        EdgeRule edgeRule = EdgeRule::Anywhere;
    };

    struct IpMatch {
        qsizetype start = 0;
        qsizetype end = 0;
    };

    [[nodiscard]] static EdgeRule edgeRuleForSeed(const QString &value);
    [[nodiscard]] QString tokenFor(const QString &real, Category category);
    [[nodiscard]] QString anonymizeIps(const QString &text);
    [[nodiscard]] QString anonymizeEmailsAndHosts(const QString &text);
    [[nodiscard]] std::vector<IpMatch> findIpMatches(const QString &text, bool ipv6) const;
    [[nodiscard]] std::vector<IpMatch> findIpSpans(const QString &text) const;
    void addLiteral(const QString &real, const QString &token, EdgeRule edgeRule = EdgeRule::Anywhere);
    /** Also seeds the spellings logs use for the value: percent encoded, escaped, QDebug byte array form and, with foldCase, other casings. */
    void addLiteralWithEncodedForm(const QString &real, const QString &token, EdgeRule edgeRule, const QByteArray &keptCharacters = {}, bool foldCase = false);
    [[nodiscard]] int childIndex(int nodeIndex, QChar character) const;
    [[nodiscard]] qsizetype longestMatchAt(const QString &text, qsizetype start, QString &token) const;
    [[nodiscard]] static bool hasValidEdges(const QString &text, qsizetype start, qsizetype end, EdgeRule edgeRule);

    QHash<QString, QString> _values; // real value -> pseudonym, one entry per distinct string
    // shortcut: one node per character, store shared name parts once if archives with 500k or more names run out of memory.
    std::vector<NameNode> _nodes = std::vector<NameNode>(1); // node 0 is the start of every name
    std::bitset<65536> _firstCharacters; // first characters of all literals, lets the scan skip most positions
    QSet<QString> _protectedValues; // values the IP pass must leave untouched (e.g. versions)
    std::array<int, static_cast<std::size_t>(Category::Email) + 1> _counters{}; // last number handed out per category
};

} // namespace OCC

#endif // OCC_ARCHIVE_ANONYMIZER_H
