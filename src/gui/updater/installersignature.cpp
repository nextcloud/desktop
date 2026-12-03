/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "updater/installersignature.h"

namespace OCC
{

bool isAcceptedInstaller(const InstallerSignature &signature, const QString &expectedSigner)
{
    return signature.status == InstallerSignature::Status::Trusted && !expectedSigner.isEmpty() && signature.signerName == expectedSigner;
}

#ifndef Q_OS_WIN
InstallerSignature readInstallerSignature(const QString &installerPath)
{
    Q_UNUSED(installerPath)
    return {};
}
#endif

}
