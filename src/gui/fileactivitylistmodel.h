/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountstate.h"
#include "activity/activitylistmodel.h"

namespace OCC {

class FileActivityListModel : public ActivityListModel
{
    Q_OBJECT
    Q_PROPERTY(QString providerFileId MEMBER _providerFileId NOTIFY providerFileIdChanged)
    Q_PROPERTY(QString localPath READ localPath WRITE setLocalPath NOTIFY localPathChanged)

public:
    explicit FileActivityListModel(QObject *parent = nullptr);

    [[nodiscard]] QString localPath() const;

Q_SIGNALS:
    void providerFileIdChanged();
    void localPathChanged();

public Q_SLOTS:
    void setLocalPath(const QString &localPath);
    void load();

protected Q_SLOTS:
    void startFetchJob() override;

private:
    QString _providerFileId;
    qint64 _objectId = -1;
    QString _localPath;
};
}
