/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef INSTALLERSIGNATURE_H
#define INSTALLERSIGNATURE_H

#include <QMetaType>
#include <QString>

namespace OCC
{

/**
 * @brief Result of checking the Authenticode signature of an update installer
 * @ingroup gui
 */
struct InstallerSignature {
    Q_GADGET

public:
    enum class Status {
        Unsigned, ///< no signature, or the file could not be checked
        Untrusted, ///< signed, but the signature or its certificate chain is not valid
        Trusted, ///< signed with a valid certificate chain up to a trusted root
    };
    Q_ENUM(Status)

    Status status = Status::Unsigned;
    QString signerName; ///< common name (CN) of the signing certificate
};

/**
 * Returns whether an installer with the given @p signature may be run:
 * its signature must be trusted and its signer must be exactly @p expectedSigner.
 * An empty @p expectedSigner accepts no installer.
 */
[[nodiscard]] bool isAcceptedInstaller(const InstallerSignature &signature, const QString &expectedSigner);

/**
 * Checks the Authenticode signature of the installer at @p installerPath,
 * including certificate revocation. Only Windows can check signatures;
 * elsewhere every file is reported as unsigned.
 */
[[nodiscard]] InstallerSignature readInstallerSignature(const QString &installerPath);

}

#endif // INSTALLERSIGNATURE_H
