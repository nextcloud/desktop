/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>

#include <memory>

namespace OCC::Mac
{

class ShareExtensionCredentialService : public QObject
{
public:
    ShareExtensionCredentialService();
    ~ShareExtensionCredentialService() override;

    void start();

private:
    void publishEndpoint();
    void publicationFinished(quint64 attempt, bool published);

    class Private;
    std::unique_ptr<Private> d;
};

}
