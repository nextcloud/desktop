/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "updater/installersignature.h"
#include "updater/updater.h"

#include <QDir>

#include <string>

// windows.h must come first: the other Windows headers rely on its types
#include <windows.h>

#include <softpub.h>
#include <wincrypt.h>
#include <wintrust.h>

namespace OCC
{

namespace
{

InstallerSignature::Status statusFromTrustResult(LONG trustResult)
{
    switch (trustResult) {
    case ERROR_SUCCESS:
        return InstallerSignature::Status::Trusted;
    case TRUST_E_NOSIGNATURE:
    case TRUST_E_SUBJECT_FORM_UNKNOWN:
    case TRUST_E_PROVIDER_UNKNOWN:
        return InstallerSignature::Status::Unsigned;
    default:
        return InstallerSignature::Status::Untrusted;
    }
}

QString signerCommonName(HANDLE trustStateData)
{
    const auto providerData = WTHelperProvDataFromStateData(trustStateData);
    if (!providerData) {
        return {};
    }
    const auto signer = WTHelperGetProvSignerFromChain(providerData, 0, FALSE, 0);
    if (!signer) {
        return {};
    }
    // index 0 of the chain is the certificate that signed the file
    const auto signerCertificate = WTHelperGetProvCertFromChain(signer, 0);
    if (!signerCertificate || !signerCertificate->pCert) {
        return {};
    }

    const auto commonNameOid = const_cast<char *>(szOID_COMMON_NAME);
    const auto nameLength = CertGetNameStringW(signerCertificate->pCert, CERT_NAME_ATTR_TYPE, 0, commonNameOid, nullptr, 0);
    // the length includes the terminating null character, so 1 means there is no common name
    if (nameLength <= 1) {
        return {};
    }
    auto name = std::wstring(nameLength, L'\0');
    CertGetNameStringW(signerCertificate->pCert, CERT_NAME_ATTR_TYPE, 0, commonNameOid, name.data(), nameLength);
    return QString::fromWCharArray(name.c_str(), static_cast<qsizetype>(nameLength - 1));
}

}

InstallerSignature readInstallerSignature(const QString &installerPath)
{
    const auto nativePath = QDir::toNativeSeparators(installerPath).toStdWString();

    WINTRUST_FILE_INFO fileInfo = {};
    fileInfo.cbStruct = sizeof(fileInfo);
    fileInfo.pcwszFilePath = nativePath.c_str();

    WINTRUST_DATA trustData = {};
    trustData.cbStruct = sizeof(trustData);
    trustData.dwUIChoice = WTD_UI_NONE;
    trustData.fdwRevocationChecks = WTD_REVOKE_WHOLECHAIN;
    trustData.dwUnionChoice = WTD_CHOICE_FILE;
    trustData.pFile = &fileInfo;
    trustData.dwStateAction = WTD_STATEACTION_VERIFY;
    trustData.dwProvFlags = WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT | WTD_DISABLE_MD2_MD4;

    GUID policy = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    const auto noUserInterface = static_cast<HWND>(INVALID_HANDLE_VALUE);
    const auto trustResult = WinVerifyTrust(noUserInterface, &policy, &trustData);

    auto signature = InstallerSignature{};
    signature.status = statusFromTrustResult(trustResult);
    if (signature.status == InstallerSignature::Status::Trusted) {
        signature.signerName = signerCommonName(trustData.hWVTStateData);
    } else {
        qCWarning(lcUpdater) << "Signature check of" << installerPath << "failed with" << Qt::hex << Qt::showbase << static_cast<quint32>(trustResult);
    }

    // releases the state data allocated by WTD_STATEACTION_VERIFY
    trustData.dwStateAction = WTD_STATEACTION_CLOSE;
    WinVerifyTrust(noUserInterface, &policy, &trustData);

    return signature;
}

}
