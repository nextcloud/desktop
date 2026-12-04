// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include "common/vfs.h"

class FakeOpenVfs final : public OCC::VfsOff
{
public:
    [[nodiscard]] Mode mode() const override
    {
        return OpenVFS;
    }

    [[nodiscard]] OCC::HydrationJob *hydrateFile(const QByteArray &fileId, const QString &targetPath) override
    {
        hydrationFileId = fileId;
        hydrationTargetPath = targetPath;
        return nullptr;
    }

    QByteArray hydrationFileId;
    QString hydrationTargetPath;
};
