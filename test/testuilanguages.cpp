/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "uilanguages.h"

#include <QDir>
#include <QFile>
#include <QTemporaryDir>
#include <QTest>

using namespace Qt::StringLiterals;
using OCC::UiLanguages;

namespace
{

QStringList codesOf(const QList<UiLanguages::Entry> &entries)
{
    auto codes = QStringList{};
    for (const auto &entry : entries) {
        codes.append(entry.code);
    }
    return codes;
}

QString displayNameOf(const QList<UiLanguages::Entry> &entries, const QString &code)
{
    for (const auto &entry : entries) {
        if (entry.code == code) {
            return entry.displayName;
        }
    }
    return {};
}

}

class TestUiLanguages : public QObject
{
    Q_OBJECT

    static bool createFile(const QDir &directory, const QString &name)
    {
        auto file = QFile{directory.filePath(name)};
        return file.open(QIODevice::WriteOnly);
    }

private Q_SLOTS:
    void availableCodesListsClientCatalogs()
    {
        QTemporaryDir translations;
        QVERIFY(translations.isValid());
        const auto directory = QDir{translations.path()};
        QVERIFY(createFile(directory, u"client_de.qm"_s));
        QVERIFY(createFile(directory, u"client_pt_BR.qm"_s));
        QVERIFY(createFile(directory, u"client_en.qm"_s));
        QVERIFY(createFile(directory, u"client_.qm"_s));
        QVERIFY(createFile(directory, u"client_fr.ts"_s));
        QVERIFY(createFile(directory, u"qt_it.qm"_s));
        QVERIFY(directory.mkdir(u"client_nl.qm"_s));

        QCOMPARE(UiLanguages::availableCodes(translations.path()), (QStringList{u"en"_s, u"de"_s, u"pt_BR"_s}));
    }

    void availableCodesOffersEnglishWithoutCatalogs()
    {
        QTemporaryDir translations;
        QVERIFY(translations.isValid());

        QCOMPARE(UiLanguages::availableCodes(translations.path()), QStringList{u"en"_s});
        QCOMPARE(UiLanguages::availableCodes(translations.filePath(u"missing"_s)), QStringList{u"en"_s});
    }

    void entriesStartWithSystemDefaultAndSortByNativeName()
    {
        const auto entries = UiLanguages::entries({u"nl"_s, u"de"_s, u"fr"_s, u"en_GB"_s});

        QCOMPARE(codesOf(entries), (QStringList{QString{}, u"en_GB"_s, u"de"_s, u"fr"_s, u"nl"_s}));
        QCOMPARE(entries.first().displayName, u"System default"_s);
        QCOMPARE(displayNameOf(entries, u"en_GB"_s), u"British English"_s);
        QCOMPARE(displayNameOf(entries, u"de"_s), u"Deutsch"_s);
        QCOMPARE(displayNameOf(entries, u"fr"_s), u"français"_s);
        QCOMPARE(displayNameOf(entries, u"nl"_s), u"Nederlands"_s);
    }

    void entriesWithoutCodesOfferOnlySystemDefault()
    {
        const auto entries = UiLanguages::entries({});

        QCOMPARE(entries.size(), 1);
        QVERIFY(entries.first().code.isEmpty());
    }

    void entriesAddTerritoryOnlyToTellVariantsApart()
    {
        const auto entries = UiLanguages::entries({u"pt_BR"_s, u"pt"_s, u"lt_LT"_s});

        QCOMPARE(displayNameOf(entries, u"pt"_s), u"português"_s);
        QCOMPARE(displayNameOf(entries, u"pt_BR"_s), u"português (Brasil)"_s);
        QCOMPARE(displayNameOf(entries, u"lt_LT"_s), u"lietuvių"_s);
    }

    void entriesShowUnknownCodesAsIs()
    {
        const auto entries = UiLanguages::entries({u"xx"_s, u"de"_s});

        QCOMPARE(codesOf(entries), (QStringList{QString{}, u"de"_s, u"xx"_s}));
        QCOMPARE(displayNameOf(entries, u"xx"_s), u"xx"_s);
    }

    void entriesSkipEmptyAndDuplicateCodes()
    {
        const auto entries = UiLanguages::entries({u"de"_s, QString{}, u"de"_s});

        QCOMPARE(codesOf(entries), (QStringList{QString{}, u"de"_s}));
    }
};

QTEST_GUILESS_MAIN(TestUiLanguages)
#include "testuilanguages.moc"
