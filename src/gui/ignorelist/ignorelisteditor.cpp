/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"

#include "folderman.h"
#include "generalsettings.h"
#include "ignorelisteditor.h"
#include "settingspanelstyle.h"
#include "ui_ignorelisteditor.h"

#include <QDir>
#include <QEvent>
#include <QPushButton>

using namespace Qt::StringLiterals;

namespace OCC
{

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

    SettingsPanelStyle::applyDialogLayout(ui->dialogLayout);
    SettingsPanelStyle::applyRowLayout(ui->globalIgnoreSettingsPanelLayout);
    SettingsPanelStyle::applyRowLayout(ui->ignoredPatternsPanelLayout);
    updatePanelStyle();

    if (!folderPath.isEmpty()) {
        const auto folder = QDir(QDir::cleanPath(folderPath));
        const auto folderName = folder.isRoot() ? QDir::toNativeSeparators(folder.absolutePath()) : folder.dirName();
        setWindowTitle(tr("Folder sync exclusions"));
        ui->globalIgnoreSettingsPanelTitle->setText(folderName);
        ui->globalIgnoreSettingsPanelContents->hide();
        ui->buttonBox->setStandardButtons(QDialogButtonBox::Save | QDialogButtonBox::Cancel);
        const auto globalLink = u"global-ignore-list"_s;
        ui->ignorePatternsDescription->setText(
            //: %1 is the internal link to the global sync exclusions editor.
            tr("These patterns apply to this folder and its subfolders.<br><a href=\"%1\">Global sync exclusions</a> also apply.").arg(globalLink));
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

    ui->buttonBox->button(QDialogButtonBox::RestoreDefaults)->setText(tr("Restore default patterns"));

    ConfigFile cfgFile;
    setupTableReadOnlyItems();
    const auto userConfig = cfgFile.excludeFile(ConfigFile::Scope::UserScope);
    ui->ignoreTableWidget->readIgnoreFile(userConfig);
    ui->ignoreTableWidget->setFocus();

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
    connect(ui->buttonBox, &QDialogButtonBox::clicked, this, &IgnoreListEditor::slotRestoreDefaults);

    ui->syncHiddenFilesCheckBox->setChecked(!FolderMan::instance()->ignoreHiddenFiles());
}

IgnoreListEditor::~IgnoreListEditor()
{
    delete ui;
}

bool IgnoreListEditor::event(QEvent *event)
{
    const auto handled = QDialog::event(event);
    if (event->type() == QEvent::ApplicationPaletteChange || event->type() == QEvent::ThemeChange) {
        updatePanelStyle();
    }
    return handled;
}

void IgnoreListEditor::updatePanelStyle()
{
    setStyleSheet(
        u"QFrame#globalIgnoreSettingsPanel, QFrame#ignoredPatternsPanel {"
        " background: %1; border: none; border-radius: 12px; margin: 0px; padding: 0px;"
        " }"_s.arg(SettingsPanelStyle::panelColorCss()));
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
