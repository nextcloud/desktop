/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"

#include "folderman.h"
#include "generalsettings.h"
#include "ignorelisteditor.h"
#include "ui_ignorelisteditor.h"

#include <QFile>
#include <QDir>
#include <QListWidget>
#include <QListWidgetItem>
#include <QMessageBox>
#include <QInputDialog>

#ifdef Q_OS_WIN
    // "light" looks too bright on dark mode on Windows only
    #define BACKGROUND_PALETTE "alternate-base"
#else
    // ...and "alternate-base" looks too bright on macOS only. On Linux/Plasma either one looked fine ...
    #define BACKGROUND_PALETTE "light"
#endif

using namespace Qt::StringLiterals;

namespace OCC {

IgnoreListEditor *IgnoreListEditor::openEditor(QWidget *parent, const QString &folderPath)
{
    const auto editor = new IgnoreListEditor(parent, folderPath);
    editor->setAttribute(Qt::WA_DeleteOnClose);
    editor->open();
    return editor;
}

IgnoreListEditor::IgnoreListEditor(QWidget *parent, const QString &folderPath)
    : QDialog(parent)
    , ui(new Ui::IgnoreListEditor)
{
    setWindowFlags(windowFlags() & ~Qt::WindowContextHelpButtonHint);
    ui->setupUi(this);

    setStyleSheet(QStringLiteral(
        "QFrame#globalIgnoreSettingsPanel, QFrame#ignoredPatternsPanel {"
        " background: palette(" BACKGROUND_PALETTE ");"
        " border: none;"
        " border-radius: 12px;"
        " margin: 0px;"
        " padding: 6px;"
        " }"
        "QWidget#globalIgnoreSettingsPanelContents, QWidget#ignoredPatternsPanelContents {"
        " background: transparent;"
        " }"));
    ui->globalIgnoreSettingsPanel->setAutoFillBackground(true);
    ui->globalIgnoreSettingsPanel->setAttribute(Qt::WA_StyledBackground, true);
    ui->globalIgnoreSettingsPanelContents->setAutoFillBackground(false);
    ui->globalIgnoreSettingsPanelContents->setAttribute(Qt::WA_StyledBackground, false);
    ui->globalIgnoreSettingsPanelContents->setContentsMargins(0, 0, 0, 0);
    ui->ignoredPatternsPanel->setAutoFillBackground(true);
    ui->ignoredPatternsPanel->setAttribute(Qt::WA_StyledBackground, true);
    ui->ignoredPatternsPanelContents->setAutoFillBackground(false);
    ui->ignoredPatternsPanelContents->setAttribute(Qt::WA_StyledBackground, false);
    ui->ignoredPatternsPanelContents->setContentsMargins(0, 0, 0, 0);

    if (!folderPath.isEmpty()) {
        const auto folder = QDir(QDir::cleanPath(folderPath));
        const auto folderName = folder.isRoot() ? QDir::toNativeSeparators(folder.absolutePath()) : folder.dirName();
        ui->globalIgnoreSettingsPanelTitle->setText(tr("Folder Ignore Settings"));
        ui->globalIgnoreSettingsPanelContents->hide();
        ui->buttonBox->setStandardButtons(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
        const auto globalLink = u"global-ignore-list"_s;
        //: %1 is the local folder name or drive root. %2 is the internal link to the global exclusion settings.
        ui->ignorePatternsDescription->setText(
            tr("These patterns apply to “%1” and its subfolders. <a href=\"%2\">Global exclusion settings</a> and patterns from parent folders also apply.")
                .arg(folderName.toHtmlEscaped(), globalLink));
        ui->ignorePatternsDescription->setTextFormat(Qt::RichText);
        ui->ignorePatternsDescription->setTextInteractionFlags(Qt::TextBrowserInteraction);
        connect(ui->ignorePatternsDescription, &QLabel::linkActivated, this, [this, globalLink](const QString &link) {
            if (link == globalLink) {
                openEditor(this);
            }
        });

        const auto ignoreFile = folder.filePath(u".sync-exclude.lst"_s);
        ui->ignoreTableWidget->readIgnoreFile(ignoreFile);
        connect(this, &QDialog::accepted, this, [this, ignoreFile] {
            ui->ignoreTableWidget->slotWriteIgnoreFile(ignoreFile);
        });
        return;
    }

    ConfigFile cfgFile;
    //FIXME This is not true. The entries are hardcoded below in setupTableReadOnlyItems
    readOnlyTooltip = tr("This entry is provided by the system at \"%1\" "
                         "and cannot be modified in this view.")
                          .arg(QDir::toNativeSeparators(cfgFile.excludeFile(ConfigFile::SystemScope)));

    setupTableReadOnlyItems();
    const auto userConfig = cfgFile.excludeFile(ConfigFile::Scope::UserScope);
    ui->ignoreTableWidget->readIgnoreFile(userConfig);

    connect(this, &QDialog::accepted, [=, this]() {
        ui->ignoreTableWidget->slotWriteIgnoreFile(userConfig);
        /* handle the hidden file checkbox */

        /* the ignoreHiddenFiles flag is a folder specific setting, but for now, it is
        * handled globally. Save it to every folder that is defined.
        * TODO this can now be fixed, simply attach this IgnoreListEditor to top-level account
        * settings
        */
        FolderMan::instance()->setIgnoreHiddenFiles(ignoreHiddenFiles());
    });
    connect(ui->buttonBox, &QDialogButtonBox::clicked,
            this, &IgnoreListEditor::slotRestoreDefaults);

    ui->syncHiddenFilesCheckBox->setChecked(!FolderMan::instance()->ignoreHiddenFiles());
}

IgnoreListEditor::~IgnoreListEditor()
{
    delete ui;
}

void IgnoreListEditor::setupTableReadOnlyItems()
{
    ui->ignoreTableWidget->addPattern(".csync_journal.db*", /*deletable=*/false, /*readonly=*/true);
    ui->ignoreTableWidget->addPattern("._sync_*.db*", /*deletable=*/false, /*readonly=*/true);
    ui->ignoreTableWidget->addPattern(".sync_*.db*", /*deletable=*/false, /*readonly=*/true);
}

bool IgnoreListEditor::ignoreHiddenFiles()
{
    return !ui->syncHiddenFilesCheckBox->isChecked();
}

void IgnoreListEditor::slotRestoreDefaults(QAbstractButton *button)
{
    if (ui->buttonBox->buttonRole(button) != QDialogButtonBox::ResetRole) {
        return;
    }

    ui->ignoreTableWidget->slotRemoveAllItems();

    ConfigFile cfgFile;
    setupTableReadOnlyItems();
    ui->ignoreTableWidget->readIgnoreFile(cfgFile.excludeFile(ConfigFile::SystemScope), false);
}

} // namespace OCC
