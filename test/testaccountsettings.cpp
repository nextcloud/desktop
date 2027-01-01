/*
 * SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QApplication>
#include <QDialog>
#include <QTextBlock>
#include <QTextCursor>
#include <QTextDocument>
#include <QTextEdit>
#include <QTextLayout>
#include <QtTest>

#include <QDialogButtonBox>
#include <QFile>
#include <QFrame>
#include <QInputDialog>
#include <QLabel>
#include <QPushButton>
#include <QTableWidget>
#include <QTemporaryDir>
#include <QVBoxLayout>

#include "account.h"
#include "foldermantestutils.h"
#include "logger.h"
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "theme.h"

#include "accountsettings.h"
#include "ignorelist/ignorelisteditor.h"
#include "ignorelist/ignorelisttablewidget.h"

using namespace OCC;
using namespace Qt::StringLiterals;

class TestAccountSettings : public QObject
{
    Q_OBJECT

    FolderManTestHelper helper;

    static QVariantMap
    shortcutCapabilities(const bool userStatusEnabled, const bool assistantEnabled, const QString &assistantVersion = QStringLiteral("1.0.9"))
    {
        return {
            {QStringLiteral("user_status"), QVariantMap{{QStringLiteral("enabled"), userStatusEnabled}}},
            {QStringLiteral("assistant"),
             QVariantMap{
                 {QStringLiteral("enabled"), assistantEnabled},
                 {QStringLiteral("version"), assistantVersion},
             }},
        };
    }

    static QPushButton *shortcutButton(const AccountSettings &settings, const char *objectName)
    {
        return settings.findChild<QPushButton *>(QString::fromLatin1(objectName));
    }

    /** @brief Creates an account backed by the test network access manager. */
    static AccountPtr accountWithFakeNetworkAccessManager()
    {
        auto *const fakeNetworkAccessManager = new FakeQNAM({});
        fakeNetworkAccessManager->setOverride(
            [fakeNetworkAccessManager](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
                return new FakePayloadReply(operation,
                                            request,
                                            QByteArrayLiteral(R"({"ocs":{"meta":{"status":"ok","statuscode":200,"message":"OK"},"data":{}}})"),
                                            fakeNetworkAccessManager);
            });

        auto account = Account::create();
        account->setUrl(QUrl(QStringLiteral("https://example.invalid")));
        account->setCredentials(new FakeCredentials{fakeNetworkAccessManager});
        return account;
    }

    struct MnemonicRendering {
        QColor background;
        QColor strongestForeground;
    };

    /** @brief Returns a palette whose window and text-editor roles use the given colours in every group. */
    static QPalette paletteWithColors(const QColor &base, const QColor &text)
    {
        auto palette = QPalette{};
        const auto windowTextValue = qGray(text.rgb());
        const auto windowText = QColor::fromRgb(windowTextValue, windowTextValue, windowTextValue);
        for (const auto group : {QPalette::Active, QPalette::Inactive, QPalette::Disabled}) {
            palette.setColor(group, QPalette::Window, base);
            palette.setColor(group, QPalette::Base, base);
            palette.setColor(group, QPalette::WindowText, windowText);
            palette.setColor(group, QPalette::Text, text);
        }
        return palette;
    }

    /** @brief Renders the text edit and returns its background and the pixel that differs most from it. */
    static MnemonicRendering renderMnemonic(QTextEdit *textEdit)
    {
        textEdit->setTextCursor(QTextCursor(textEdit->document()));
        const auto image = textEdit->viewport()->grab().toImage();
        auto rendering = MnemonicRendering{image.pixelColor(0, 0), {}};
        auto strongestDifference = -1;
        for (auto y = 0; y < image.height(); ++y) {
            for (auto x = 0; x < image.width(); ++x) {
                const auto pixel = image.pixelColor(x, y);
                const auto difference = qAbs(qGray(pixel.rgb()) - qGray(rendering.background.rgb()));
                if (difference > strongestDifference) {
                    strongestDifference = difference;
                    rendering.strongestForeground = pixel;
                }
            }
        }
        return rendering;
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
    }

    void test_whenAccountStateIsNotConnected_doesNotCrash()
    {
        auto account = Account::create();
        auto accountState = new FakeAccountState(account);
        accountState->setStateForTesting(OCC::AccountState::SignedOut);
        QCOMPARE_EQ(accountState->state(), OCC::AccountState::SignedOut);
        AccountSettings a(accountState);
    }

    void test_whenAccountStateIsConnected_doesNotCrash()
    {
        // this occurred because ConnectionValidator used to set the account
        // inside a Account's _e2e member, instead of letting Account itself
        // do that.

        auto account = Account::create();
        auto accountState = new FakeAccountState(account);
        QCOMPARE_EQ(accountState->state(), OCC::AccountState::Connected);
        AccountSettings a(accountState);
    }

    void test_accountSectionsFollowExpectedOrder()
    {
        auto account = Account::create();
        auto accountState = FakeAccountState(account);
        AccountSettings settings(&accountState);

        const auto layout = settings.findChild<QVBoxLayout *>(QStringLiteral("verticalLayout_2"));
        const auto shortcutsPanel = settings.findChild<QWidget *>(QStringLiteral("accountShortcutsPanel"));
        const auto syncFoldersPanel = settings.findChild<QWidget *>(QStringLiteral("syncFoldersPanel"));
        const auto fileProviderPanel = settings.findChild<QWidget *>(QStringLiteral("fileProviderMaintenancePanel"));
        const auto encryptionPanel = settings.findChild<QWidget *>(QStringLiteral("encryptionPanel"));
        const auto connectionPanel = settings.findChild<QWidget *>(QStringLiteral("accountStatusPanel"));
        const auto accountActionsPanel = settings.findChild<QWidget *>(QStringLiteral("accountActionsPanel"));
        QVERIFY(layout);
        QVERIFY(shortcutsPanel);
        QVERIFY(syncFoldersPanel);
        QVERIFY(fileProviderPanel);
        QVERIFY(qobject_cast<QFrame *>(fileProviderPanel));
        QVERIFY(encryptionPanel);
        QVERIFY(connectionPanel);
        QVERIFY(accountActionsPanel);

        QVERIFY(layout->indexOf(shortcutsPanel) < layout->indexOf(syncFoldersPanel));
        QVERIFY(layout->indexOf(syncFoldersPanel) < layout->indexOf(fileProviderPanel));
        QVERIFY(layout->indexOf(fileProviderPanel) < layout->indexOf(encryptionPanel));
        QVERIFY(layout->indexOf(encryptionPanel) < layout->indexOf(connectionPanel));
        QVERIFY(layout->indexOf(connectionPanel) < layout->indexOf(accountActionsPanel));
        QCOMPARE(fileProviderPanel->layout()->contentsMargins(), shortcutsPanel->layout()->contentsMargins());
    }

    void test_accountShortcutsFollowConnectionState()
    {
        auto account = accountWithFakeNetworkAccessManager();
        account->setCapabilities(shortcutCapabilities(true, true));
        auto accountState = FakeAccountState(account);
        AccountSettings settings(&accountState);

        const auto activitiesButton = shortcutButton(settings, "activitiesShortcutButton");
        const auto userStatusButton = shortcutButton(settings, "userStatusShortcutButton");
        const auto assistantButton = shortcutButton(settings, "assistantShortcutButton");
        const auto searchButton = shortcutButton(settings, "searchShortcutButton");
        QVERIFY(activitiesButton);
        QVERIFY(userStatusButton);
        QVERIFY(assistantButton);
        QVERIFY(searchButton);
        QVERIFY(!activitiesButton->isHidden());
        QVERIFY(!userStatusButton->isHidden());
        QVERIFY(!assistantButton->isHidden());
        QVERIFY(!searchButton->isHidden());

        accountState.setStateForTesting(AccountState::SignedOut);
        QVERIFY(activitiesButton->isHidden());
        QVERIFY(userStatusButton->isHidden());
        QVERIFY(assistantButton->isHidden());
        QVERIFY(searchButton->isHidden());

        accountState.setStateForTesting(AccountState::Connected);
        QVERIFY(!activitiesButton->isHidden());
        QVERIFY(!userStatusButton->isHidden());
        QVERIFY(!assistantButton->isHidden());
        QVERIFY(!searchButton->isHidden());
    }

    void test_accountShortcutLabelsMatchDedicatedWindows()
    {
        auto account = Account::create();
        auto accountState = FakeAccountState(account);
        AccountSettings settings(&accountState);

        QCOMPARE(shortcutButton(settings, "activitiesShortcutButton")->text(), QCoreApplication::translate("ActivitiesWindow", "Activities"));
        QCOMPARE(shortcutButton(settings, "userStatusShortcutButton")->text(), QCoreApplication::translate("UserStatusWindow", "Online status"));
        QCOMPARE(shortcutButton(settings, "assistantShortcutButton")->text(), QCoreApplication::translate("AssistantWindow", "Assistant"));
        QCOMPARE(shortcutButton(settings, "searchShortcutButton")->text(), QCoreApplication::translate("SearchWindow", "Search"));
    }

    void test_assistantShortcutIconUsesLightPaletteForeground()
    {
        auto account = accountWithFakeNetworkAccessManager();
        account->setCapabilities(shortcutCapabilities(true, true));
        auto accountState = FakeAccountState(account);
        auto parent = QWidget{};
        auto lightPalette = parent.palette();
        lightPalette.setColor(QPalette::Base, Qt::white);
        parent.setPalette(lightPalette);
        AccountSettings settings(&accountState, &parent);

        const auto assistantButton = shortcutButton(settings, "assistantShortcutButton");
        QVERIFY(assistantButton);

        const auto iconImage = assistantButton->icon().pixmap(QSize(24, 24)).toImage();
        QVERIFY(!iconImage.isNull());
        auto foregroundPixel = QColor{};
        for (auto y = 0; y < iconImage.height(); ++y) {
            for (auto x = 0; x < iconImage.width(); ++x) {
                const auto pixel = iconImage.pixelColor(x, y);
                if (pixel.alpha() > foregroundPixel.alpha()) {
                    foregroundPixel = pixel;
                }
            }
        }
        QVERIFY(foregroundPixel.alpha() > 0);
        QVERIFY(Theme::isDarkColor(foregroundPixel));
    }

    void test_accountShortcutsFollowLiveCapabilities()
    {
        auto account = accountWithFakeNetworkAccessManager();
        auto accountState = FakeAccountState(account);
        AccountSettings settings(&accountState);

        const auto activitiesButton = shortcutButton(settings, "activitiesShortcutButton");
        const auto userStatusButton = shortcutButton(settings, "userStatusShortcutButton");
        const auto assistantButton = shortcutButton(settings, "assistantShortcutButton");
        const auto searchButton = shortcutButton(settings, "searchShortcutButton");
        QVERIFY(activitiesButton);
        QVERIFY(userStatusButton);
        QVERIFY(assistantButton);
        QVERIFY(searchButton);
        QVERIFY(!activitiesButton->isHidden());
        QVERIFY(userStatusButton->isHidden());
        QVERIFY(assistantButton->isHidden());
        QVERIFY(!searchButton->isHidden());

        account->setCapabilities(shortcutCapabilities(true, true, QStringLiteral("1.0.8")));
        QVERIFY(!userStatusButton->isHidden());
        QVERIFY(assistantButton->isHidden());

        account->setCapabilities(shortcutCapabilities(true, true));
        QVERIFY(!userStatusButton->isHidden());
        QVERIFY(!assistantButton->isHidden());

        account->setCapabilities(shortcutCapabilities(false, false));
        QVERIFY(userStatusButton->isHidden());
        QVERIFY(assistantButton->isHidden());
    }

    void test_accountShortcutButtonsEmitAccountSpecificRequests()
    {
        auto account = accountWithFakeNetworkAccessManager();
        account->setCapabilities(shortcutCapabilities(true, true));
        auto accountState = FakeAccountState(account);
        AccountSettings settings(&accountState);

        AccountState *activitiesAccount = nullptr;
        AccountState *userStatusAccount = nullptr;
        AccountState *assistantAccount = nullptr;
        AccountState *searchAccount = nullptr;
        connect(&settings, &AccountSettings::showIssuesList, this, [&activitiesAccount](AccountState *requestedAccount) {
            activitiesAccount = requestedAccount;
        });
        connect(&settings, &AccountSettings::showUserStatus, this, [&userStatusAccount](AccountState *requestedAccount) {
            userStatusAccount = requestedAccount;
        });
        connect(&settings, &AccountSettings::showAssistant, this, [&assistantAccount](AccountState *requestedAccount) {
            assistantAccount = requestedAccount;
        });
        connect(&settings, &AccountSettings::showSearch, this, [&searchAccount](AccountState *requestedAccount) {
            searchAccount = requestedAccount;
        });

        shortcutButton(settings, "activitiesShortcutButton")->click();
        shortcutButton(settings, "userStatusShortcutButton")->click();
        shortcutButton(settings, "assistantShortcutButton")->click();
        shortcutButton(settings, "searchShortcutButton")->click();

        QCOMPARE(activitiesAccount, &accountState);
        QCOMPARE(userStatusAccount, &accountState);
        QCOMPARE(assistantAccount, &accountState);
        QCOMPARE(searchAccount, &accountState);
    }

    void test_mnemonicDialog_wrapsLongMnemonic()
    {
        auto account = Account::create();
        auto accountState = new FakeAccountState(account);
        accountState->setStateForTesting(AccountState::SignedOut);
        AccountSettings accountSettings(accountState);

        const auto mnemonic = QStringLiteral(
            "squirrel purchase favorite document remember solution "
            "language discover umbrella tomorrow exercise mountain");

        auto dialogFound = false;
        auto textEditFound = false;
        auto readOnly = false;
        auto displayedMnemonic = QString{};
        auto lineWrapMode = QTextEdit::NoWrap;
        auto horizontalScrollBarPolicy = Qt::ScrollBarAsNeeded;
        auto dialogExposed = false;
        auto initialDialogWidth = 0;
        auto resizedDialogWidth = 0;
        auto initialTextEditWidth = 0;
        auto resizedTextEditWidth = 0;
        auto visualLineCount = 0;

        QMetaObject::invokeMethod(this, [&] {
            const auto dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget());

            if (!dialog) {
                QApplication::closeAllWindows();
                return;
            }

            dialogFound = true;
            dialogExposed = QTest::qWaitForWindowExposed(dialog);
            initialDialogWidth = dialog->width();

            const auto mnemonicTextEdit = dialog->findChild<QTextEdit *>(QStringLiteral("mnemonicTextEdit"));

            if (mnemonicTextEdit) {
                textEditFound = true;
                initialTextEditWidth = mnemonicTextEdit->width();
            }

            dialog->resize(initialDialogWidth / 2, dialog->height());

            QMetaObject::invokeMethod(dialog, [&, dialog, mnemonicTextEdit] {
                resizedDialogWidth = dialog->width();

                if (mnemonicTextEdit) {
                    resizedTextEditWidth = mnemonicTextEdit->width();
                    readOnly = mnemonicTextEdit->isReadOnly();
                    displayedMnemonic = mnemonicTextEdit->toPlainText();
                    lineWrapMode = mnemonicTextEdit->lineWrapMode();
                    horizontalScrollBarPolicy = mnemonicTextEdit->horizontalScrollBarPolicy();

                    const auto textLayout = mnemonicTextEdit->document()->firstBlock().layout();

                    if (textLayout) {
                        visualLineCount = textLayout->lineCount();
                    }
                }

                dialog->accept();
            }, Qt::QueuedConnection);
        }, Qt::QueuedConnection);

        const auto invoked = QMetaObject::invokeMethod(&accountSettings, "displayMnemonic", Qt::DirectConnection, Q_ARG(QString, mnemonic));

        QVERIFY(invoked);
        QVERIFY(dialogFound);
        QVERIFY(textEditFound);
        QVERIFY(readOnly);
        QCOMPARE(displayedMnemonic, mnemonic);
        QCOMPARE(lineWrapMode, QTextEdit::WidgetWidth);
        QCOMPARE(horizontalScrollBarPolicy, Qt::ScrollBarAlwaysOff);
        QVERIFY(dialogExposed);
        QVERIFY(resizedDialogWidth < initialDialogWidth);
        QVERIFY(resizedTextEditWidth < initialTextEditWidth);
        QVERIFY(visualLineCount > 1);
    }

    void test_mnemonicDialog_followsPaletteAtRuntime()
    {
        using namespace Qt::StringLiterals;

        auto account = Account::create();
        auto accountState = new FakeAccountState(account);
        accountState->setStateForTesting(AccountState::SignedOut);
        AccountSettings accountSettings(accountState);

        const auto originalPalette = QApplication::palette();
        const auto darkPalette = paletteWithColors(QColor(0x1e1e1e), QColor(0x70f0f0));
        const auto lightPalette = paletteWithColors(QColor(0xffffff), QColor(0x701070));
        QApplication::setPalette(darkPalette);

        auto textEditFound = false;
        auto darkRendering = MnemonicRendering{};
        auto lightRendering = MnemonicRendering{};

        QMetaObject::invokeMethod(
            this,
            [&] {
                const auto dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget());
                if (!dialog) {
                    QApplication::closeAllWindows();
                    return;
                }

                const auto mnemonicTextEdit = dialog->findChild<QTextEdit *>(u"mnemonicTextEdit"_s);
                if (mnemonicTextEdit) {
                    textEditFound = true;
                    darkRendering = renderMnemonic(mnemonicTextEdit);
                    QApplication::setPalette(lightPalette);
                    QCoreApplication::processEvents();
                    lightRendering = renderMnemonic(mnemonicTextEdit);
                }
                dialog->accept();
            },
            Qt::QueuedConnection);

        QMetaObject::invokeMethod(&accountSettings, "displayMnemonic", Qt::DirectConnection, Q_ARG(QString, u"squirrel purchase favorite document"_s));
        QApplication::setPalette(originalPalette);

        QVERIFY(textEditFound);
        // Glyph antialiasing blends the Text colour with the neutral background.
        constexpr auto hueToleranceDegrees = 15;
        QCOMPARE(darkRendering.background, darkPalette.color(QPalette::Base));
        QVERIFY(!Theme::isDarkColor(darkRendering.strongestForeground));
        QVERIFY(qAbs(darkRendering.strongestForeground.hsvHue() - darkPalette.color(QPalette::Text).hsvHue()) <= hueToleranceDegrees);
        QCOMPARE(lightRendering.background, lightPalette.color(QPalette::Base));
        QVERIFY(Theme::isDarkColor(lightRendering.strongestForeground));
        QVERIFY(qAbs(lightRendering.strongestForeground.hsvHue() - lightPalette.color(QPalette::Text).hsvHue()) <= hueToleranceDegrees);
    }

    void test_globalIgnoreList_initialFocus()
    {
        IgnoreListEditor editor;
        editor.show();

        const auto table = editor.findChild<QTableWidget *>();
        QVERIFY(table);
        QCOMPARE(editor.focusWidget(), table);
        const auto toggle = editor.findChild<QAbstractButton *>(u"syncHiddenFilesCheckBox"_s);
        QVERIFY(toggle);
        QVERIFY(toggle->focusPolicy() & Qt::TabFocus);
    }

    void test_globalIgnoreList_hasScopeDescription()
    {
        IgnoreListEditor editor;

        QCOMPARE(editor.windowTitle(), u"Global sync exclusions"_s);
        const auto heading = editor.findChild<QLabel *>(u"globalIgnoreSettingsPanelTitle"_s);
        QVERIFY(heading);
        QCOMPARE(heading->text(), u"All accounts"_s);
        const auto descriptionLabel = editor.findChild<QLabel *>(u"ignorePatternsDescription"_s);

        const auto controls = editor.findChild<QWidget *>(u"globalIgnoreSettingsPanelContents"_s);
        QVERIFY(controls && controls->isVisibleTo(&editor));
        const auto buttons = editor.findChild<QDialogButtonBox *>();
        QVERIFY(buttons && buttons->standardButtons().testFlag(QDialogButtonBox::RestoreDefaults));
        QCOMPARE(buttons->button(QDialogButtonBox::RestoreDefaults)->text(), u"Restore default patterns"_s);
        QVERIFY(buttons->button(QDialogButtonBox::Save));
        QVERIFY(descriptionLabel);
        QCOMPARE(descriptionLabel->text(), u"These settings apply to all synced folders on this device."_s);
    }

    void test_globalIgnoreList_explainsReadOnlyPatterns()
    {
        IgnoreListEditor editor;
        const auto table = editor.findChild<QTableWidget *>();
        QVERIFY(table && table->columnCount() == 2);
        const auto tooltip = u"This pattern is required by %1 and cannot be changed."_s.arg(Theme::instance()->appNameGUI());
        for (auto column = 0; column < table->columnCount(); ++column) {
            const auto item = table->item(0, column);
            QVERIFY(item && !item->flags().testFlag(Qt::ItemIsEnabled));
            QCOMPARE(item->toolTip(), tooltip);
        }
    }

    void test_specificIgnoreList_hasScopeDescription()
    {
        QTemporaryDir temporaryFolder(QDir(QDir::tempPath()).filePath(u"Folder & Name-XXXXXX"_s));
        QVERIFY(temporaryFolder.isValid());
        IgnoreListEditor editor(nullptr, temporaryFolder.path());
        QCOMPARE(editor.windowTitle(), u"Folder sync exclusions"_s);
        const auto firstPanel = editor.findChild<QFrame *>(u"globalIgnoreSettingsPanel"_s);
        QVERIFY(firstPanel);
        const auto heading = firstPanel->findChild<QLabel *>(u"globalIgnoreSettingsPanelTitle"_s);
        QVERIFY(heading);
        QCOMPARE(heading->textFormat(), Qt::PlainText);
        QCOMPARE(heading->text(), QFileInfo(temporaryFolder.path()).fileName());
        const auto descriptionLabel = firstPanel->findChild<QLabel *>(u"ignorePatternsDescription"_s);
        QVERIFY(descriptionLabel && descriptionLabel->isVisibleTo(&editor));
        QVERIFY(descriptionLabel->text().contains(u"this folder and its subfolders"_s));
        const auto controls = firstPanel->findChild<QWidget *>(u"globalIgnoreSettingsPanelContents"_s);
        QVERIFY(controls && controls->isHidden());
        const auto buttons = editor.findChild<QDialogButtonBox *>();
        QVERIFY(buttons);
        QCOMPARE(buttons->standardButtons(), QDialogButtonBox::Save | QDialogButtonBox::Cancel);
        const auto patternsPanel = editor.findChild<QFrame *>(u"ignoredPatternsPanel"_s);
        QVERIFY(patternsPanel && patternsPanel->findChild<IgnoreListTableWidget *>());
        QVERIFY(descriptionLabel->text().contains(u"href=\"global-ignore-list\""_s));

        QCOMPARE(descriptionLabel->textFormat(), Qt::RichText);
        QVERIFY(descriptionLabel->wordWrap());
        QVERIFY(!descriptionLabel->openExternalLinks());
    }

    void test_folderIgnoreList_displaysNativeRootPath()
    {
        const auto root = QDir::rootPath();
        IgnoreListEditor editor(nullptr, root);
        const auto heading = editor.findChild<QLabel *>(u"globalIgnoreSettingsPanelTitle"_s);
        QVERIFY(heading);
        QCOMPARE(heading->text(), QDir::toNativeSeparators(root));
    }

    void test_folderIgnoreList_addPattern_data()
    {
        QTest::addColumn<QString>("pattern");
        QTest::addColumn<bool>("accept");
        QTest::addColumn<int>("expectedRows");
        QTest::newRow("add") << u"*.tmp"_s << true << 1;
        QTest::newRow("empty") << QString{} << true << 0;
        QTest::newRow("cancel") << u"*.tmp"_s << false << 0;
    }

    void test_folderIgnoreList_addPattern()
    {
        QFETCH(QString, pattern);
        QFETCH(bool, accept);
        QFETCH(int, expectedRows);
        QTemporaryDir folder;
        QVERIFY(folder.isValid());
        IgnoreListEditor editor(nullptr, folder.path());
        const auto add = editor.findChild<QPushButton *>(u"addPushButton"_s);
        QVERIFY(add);
        add->click();
        const auto input = editor.findChild<QInputDialog *>();
        QVERIFY(input);
        QCOMPARE(input->windowTitle(), u"Add exclusion pattern"_s);
        QCOMPARE(input->okButtonText(), u"Add"_s);
        input->setTextValue(pattern);
        if (accept) {
            input->accept();
        } else {
            input->reject();
        }
        const auto table = editor.findChild<QTableWidget *>();
        QVERIFY(table);
        QCOMPARE(table->rowCount(), expectedRows);
        if (expectedRows) {
            QCOMPARE(table->item(0, 0)->text(), pattern);
            QVERIFY(table->item(0, 0)->toolTip().isEmpty());
        }
    }

    void test_folderIgnoreList_savesOnlyOnAccept()
    {
        QTemporaryDir folder;
        QVERIFY(folder.isValid());
        QFile file(folder.filePath(u".sync-exclude.lst"_s));
        QVERIFY(file.open(QIODevice::WriteOnly));
        QCOMPARE(file.write("*.bak\n"), 6);
        file.close();

        for (const auto accept : {false, true}) {
            IgnoreListEditor editor(nullptr, folder.path());
            const auto table = editor.findChild<IgnoreListTableWidget *>();
            QVERIFY(table);
            table->addPattern(u"*.tmp"_s, false, false);
            const auto buttons = editor.findChild<QDialogButtonBox *>(u"buttonBox"_s);
            QVERIFY(buttons);
            const auto button = buttons->button(accept ? QDialogButtonBox::Save : QDialogButtonBox::Cancel);
            QVERIFY(button);
            button->click();
            QVERIFY(file.open(QIODevice::ReadOnly));
            QCOMPARE(file.readAll(), accept ? "*.bak\n*.tmp\n"_ba : "*.bak\n"_ba);
            file.close();
        }
    }
};

QTEST_MAIN(TestAccountSettings)
#include "testaccountsettings.moc"
