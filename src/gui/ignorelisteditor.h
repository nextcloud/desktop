/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef IGNORELISTEDITOR_H
#define IGNORELISTEDITOR_H

#include <QDialog>

class QListWidgetItem;
class QAbstractButton;

namespace OCC {

namespace Ui {
    class IgnoreListEditor;
}

/**
 * @brief The IgnoreListEditor class
 * @ingroup gui
 */
class IgnoreListEditor : public QDialog
{
    Q_OBJECT

public:
    explicit IgnoreListEditor(QWidget *parent = nullptr, const QString &folderPath = {});
    ~IgnoreListEditor() override;

    static IgnoreListEditor *openEditor(QWidget *parent, const QString &folderPath = {});
    bool ignoreHiddenFiles();

protected:
    bool event(QEvent *event) override;

private Q_SLOTS:
    void slotRestoreDefaults(QAbstractButton *button);

private:
    void updatePanelStyle();
    void setupTableReadOnlyItems();
    Ui::IgnoreListEditor *ui;
};

} // namespace OCC

#endif // IGNORELISTEDITOR_H
