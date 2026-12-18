/*
 * SPDX-FileCopyrightText: 2019 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ignorelisttablewidget.h"
#include "ui_ignorelisttablewidget.h"

#include "folderman.h"
#include "theme.h"

#include <QFile>
#include <QInputDialog>
#include <QMessageBox>

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "macOS/fileprovider.h"
#include "macOS/fileproviderxpc.h"
#endif

namespace OCC {

static constexpr int patternCol = 0;
static constexpr int deletableCol = 1;
static constexpr int readOnlyRows = 3;

IgnoreListTableWidget::IgnoreListTableWidget(QWidget *parent)
    : QWidget(parent)
    , ui(new Ui::IgnoreListTableWidget)
{
    setWindowFlags(windowFlags() & ~Qt::WindowContextHelpButtonHint);
    ui->setupUi(this);

    ui->descriptionLabel->setText(
        //: %1 is the application name. Keep the example patterns inside the code tags unchanged.
        tr("<p>Files and folders that match a pattern are excluded from sync.</p>"
           "<p>Use <code>*</code> to match any number of characters. For example, <code>*.tmp</code> excludes files ending in <code>.tmp</code>.</p>"
           "<p>End a pattern with <code>/</code> to match folders only. For example, <code>Cache/</code> excludes every folder named "
           "<code>Cache</code> and its contents, at any level.</p>"
           "<p><b>Allow deletion</b> lets %1 delete matching items when removing their parent folder. "
           "This is useful for cache files such as <code>Thumbs.db</code>.</p>")
            .arg(Theme::instance()->appNameGUI().toHtmlEscaped()));

    ui->removePushButton->setEnabled(false);
    connect(ui->tableWidget, &QTableWidget::itemSelectionChanged,
            this, &IgnoreListTableWidget::slotItemSelectionChanged);
    connect(ui->removePushButton, &QAbstractButton::clicked,
            this, &IgnoreListTableWidget::slotRemoveCurrentItem);
    connect(ui->addPushButton, &QAbstractButton::clicked,
            this, &IgnoreListTableWidget::slotAddPattern);
    connect(ui->removeAllPushButton, &QAbstractButton::clicked,
            this, &IgnoreListTableWidget::slotRemoveAllItems);

    ui->tableWidget->resizeColumnsToContents();
    ui->tableWidget->horizontalHeader()->setSectionResizeMode(patternCol, QHeaderView::Stretch);
    ui->tableWidget->verticalHeader()->setVisible(false);
}

IgnoreListTableWidget::~IgnoreListTableWidget()
{
    delete ui;
}

void IgnoreListTableWidget::slotItemSelectionChanged()
{
    const auto item = ui->tableWidget->currentItem();
    if (!item) {
        ui->removePushButton->setEnabled(false);
        return;
    }

    const auto enable = item->flags() & Qt::ItemIsEnabled;
    ui->removePushButton->setEnabled(enable);
}

void IgnoreListTableWidget::slotRemoveCurrentItem()
{
    ui->tableWidget->removeRow(ui->tableWidget->currentRow());
    if (ui->tableWidget->rowCount() == readOnlyRows) {
        ui->removeAllPushButton->setEnabled(false);
    }
}

void IgnoreListTableWidget::slotRemoveAllItems()
{
    ui->tableWidget->setRowCount(0);
}

void IgnoreListTableWidget::slotWriteIgnoreFile(const QString &file)
{
    QFile ignores(file);

    if (ignores.open(QIODevice::WriteOnly)) {
        // rewrites the whole file since now the user can also remove system patterns
        QFile::resize(file, 0);

        for (auto row = 0; row < ui->tableWidget->rowCount(); ++row) {
            const auto patternItem = ui->tableWidget->item(row, patternCol);
            const auto deletableItem = ui->tableWidget->item(row, deletableCol);

            if (patternItem->flags() & Qt::ItemIsEnabled) {
                QByteArray prepend;
                if (deletableItem->checkState() == Qt::Checked) {
                    prepend = "]";
                } else if (patternItem->text().startsWith('#')) {
                    prepend = "\\";
                }
                ignores.write(prepend + patternItem->text().toUtf8() + '\n');
            }
        }
    } else {
        //: %1 is the path to the file containing the exclusion patterns.
        const auto message = tr("Could not save changes to “%1”.").arg(file);
        QMessageBox::warning(this, tr("Could not save exclusions"), message);
    }
    ignores.close(); //close the file before reloading stuff.

    const auto folderMan = FolderMan::instance();

    // We need to force a remote discovery after a change of the ignore list.
    // Otherwise we would not download the files/directories that are no longer
    // ignored (because the remote etag did not change)   (issue #3172)
    for (const auto folder : std::as_const(folderMan->map())) {
        folder->journalDb()->forceRemoteDiscoveryNextSync();
        folderMan->scheduleFolder(folder);
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    Mac::FileProvider::instance()->xpc()->setIgnoreList();
#endif
}

void IgnoreListTableWidget::slotAddPattern()
{
    const auto dialog = new QInputDialog(this);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setWindowTitle(tr("Add exclusion pattern"));
    dialog->setLabelText(tr("Enter a pattern, e.g. <code>*.tmp</code> or <code>Cache/</code>"));
    dialog->setOkButtonText(tr("Add"));
    connect(dialog, &QInputDialog::textValueSelected, this, [this](const QString &pattern) {
        if (!pattern.isEmpty()) {
            addPattern(pattern, false, false);
            ui->tableWidget->scrollToBottom();
        }
    });
    dialog->open();
}

void IgnoreListTableWidget::readIgnoreFile(const QString &file, const bool readOnly)
{
    QFile ignores(file);

    if (ignores.open(QIODevice::ReadOnly)) {
        while (!ignores.atEnd()) {
            auto line = QString::fromUtf8(ignores.readLine());
            line.chop(1);
            if (line == QStringLiteral("\\#*#")) {
                continue;
            }

            if (!line.isEmpty() && !line.startsWith("#")) {
                auto deletable = false;
                if (line.startsWith(']')) {
                    deletable = true;
                    line = line.mid(1);
                }
                addPattern(line, deletable, readOnly);
            }
        }
    }
}

int IgnoreListTableWidget::addPattern(const QString &pattern, const bool deletable, const bool readOnly)
{
    const auto newRow = ui->tableWidget->rowCount();
    ui->tableWidget->setRowCount(newRow + 1);

    const auto patternItem = new QTableWidgetItem;
    patternItem->setText(pattern);
    ui->tableWidget->setItem(newRow, patternCol, patternItem);

    const auto deletableItem = new QTableWidgetItem;
    deletableItem->setFlags(Qt::ItemIsUserCheckable | Qt::ItemIsEnabled);
    deletableItem->setCheckState(deletable ? Qt::Checked : Qt::Unchecked);
    ui->tableWidget->setItem(newRow, deletableCol, deletableItem);

    if (readOnly) {
        patternItem->setFlags(patternItem->flags() ^ Qt::ItemIsEnabled);
        //: %1 is the application name.
        const auto tooltip = tr("This pattern is required by %1 and cannot be changed.").arg(Theme::instance()->appNameGUI());
        patternItem->setToolTip(tooltip);
        deletableItem->setToolTip(tooltip);
        deletableItem->setFlags(deletableItem->flags() ^ Qt::ItemIsEnabled);
    }

    ui->removeAllPushButton->setEnabled(true);

    return newRow;
}

} // namespace OCC
