/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "encryptedfoldermetadatahandler.h"
#include "owncloudpropagator.h"
#include "syncfileitem.h"

#include <QScopedPointer>

namespace OCC {

class FolderMetadata;

class OWNCLOUDSYNC_EXPORT UpdateE2eeFolderMetadataJob : public PropagateItemJob
{
    Q_OBJECT

public:
    explicit UpdateE2eeFolderMetadataJob(OwncloudPropagator *propagator, const SyncFileItemPtr &item, const QString &encryptedRemotePath);

    [[nodiscard]] JobParallelism parallelism() const override;

private Q_SLOTS:
    void start() override;
    void slotFetchMetadataJobFinished(int httpReturnCode, const QString &message);
    void finishMetadataUpdate(int httpReturnCode, const QString &message);

Q_SIGNALS:
    void fileDropMetadataParsedAndAdjusted(const OCC::FolderMetadata *const metadata);

private:
    QString _encryptedRemotePath;

    QScopedPointer<EncryptedFolderMetadataHandler> _encryptedFolderMetadataHandler;
};

}
