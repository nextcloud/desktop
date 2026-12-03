/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "uilanguages.h"

#include "config.h"

#include <QCollator>
#include <QDir>
#include <QHash>
#include <QLocale>
#include <QLoggingCategory>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace OCC
{

Q_LOGGING_CATEGORY(lcUiLanguages, "nextcloud.gui.uilanguages", QtInfoMsg)

namespace
{

constexpr auto catalogPrefix = "client_"_L1;
constexpr auto catalogSuffix = ".qm"_L1;
constexpr auto sourceLanguageCode = "en"_L1;

bool namesTerritory(const QString &code)
{
    return code.contains(u'_') || code.contains(u'-');
}

}

QString UiLanguages::translationsPath()
{
    const auto devTrPath = QCoreApplication::applicationDirPath() + "/../src/gui/"_L1;
    if (QDir(devTrPath).exists()) {
        // might miss Qt, QtKeyChain, etc.
        qCWarning(lcUiLanguages) << "Running from build location! Translations may be incomplete!";
        return devTrPath;
    }
#if defined(Q_OS_WIN)
    return QCoreApplication::applicationDirPath() + "/i18n/"_L1;
#elif defined(Q_OS_MACOS)
    return QCoreApplication::applicationDirPath() + "/../Resources/Translations"_L1; // path defaults to app dir.
#elif defined(Q_OS_UNIX)
    if (qEnvironmentVariableIsSet("APPIMAGE")) {
        return QCoreApplication::applicationDirPath() + QLatin1String("/../share/" APPLICATION_EXECUTABLE "/i18n/");
    } else {
        return QString::fromLatin1(SHAREDIR "/" APPLICATION_EXECUTABLE "/i18n/");
    }
#endif
}

QStringList UiLanguages::availableCodes(const QString &directory)
{
    auto codes = QStringList{sourceLanguageCode};
    const auto catalogs = QDir{directory}.entryList({QString{catalogPrefix + u'*' + catalogSuffix}}, QDir::Files);
    for (const auto &catalog : catalogs) {
        const auto code = catalog.sliced(catalogPrefix.size(), catalog.size() - catalogPrefix.size() - catalogSuffix.size());
        if (!code.isEmpty() && !codes.contains(code)) {
            codes.append(code);
        }
    }
    return codes;
}

QList<UiLanguages::Entry> UiLanguages::entries(const QStringList &codes)
{
    auto languages = QList<Entry>{};
    auto nameCounts = QHash<QString, int>{};
    for (const auto &code : codes) {
        const auto alreadyListed = std::any_of(languages.cbegin(), languages.cend(), [&code](const Entry &entry) {
            return entry.code == code;
        });
        if (code.isEmpty() || alreadyListed) {
            continue;
        }

        const auto locale = QLocale{code};
        const auto nativeName = locale.language() == QLocale::C ? QString{} : locale.nativeLanguageName();
        const auto displayName = nativeName.isEmpty() ? code : nativeName;
        languages.append({code, displayName});
        ++nameCounts[displayName];
    }

    // Regional variants sharing a language name, such as es_AR and es_CL, are told apart by their territory.
    for (auto &entry : languages) {
        if (nameCounts.value(entry.displayName) > 1 && namesTerritory(entry.code)) {
            entry.displayName = u"%1 (%2)"_s.arg(entry.displayName, QLocale{entry.code}.nativeTerritoryName());
        }
    }

    // Case-folded so the order does not depend on whether the platform collator ignores case.
    const auto collator = QCollator{};
    std::sort(languages.begin(), languages.end(), [&collator](const Entry &lhs, const Entry &rhs) {
        const auto order = collator.compare(lhs.displayName.toCaseFolded(), rhs.displayName.toCaseFolded());
        return order == 0 ? lhs.code < rhs.code : order < 0;
    });

    languages.prepend({QString{}, tr("System default")});
    return languages;
}

} // namespace OCC
