/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "accountsetupcommandlinemanager.h"
#include "accountsetupfromcommandlinejob.h"

namespace OCC
{
Q_LOGGING_CATEGORY(lcAccountSetupCommandLineManager, "nextcloud.gui.accountsetupcommandlinemanager", QtInfoMsg)

AccountSetupCommandLineManager *AccountSetupCommandLineManager::_instance = nullptr;

AccountSetupCommandLineManager::AccountSetupCommandLineManager(QObject *parent)
    : QObject{parent}
{
}

AccountSetupCommandLineManager *AccountSetupCommandLineManager::instance()
{
    if (!_instance) {
        _instance = new AccountSetupCommandLineManager();
    }
    return _instance;
}

void AccountSetupCommandLineManager::destroy()
{
    if (_instance) {
        _instance->deleteLater();
        _instance = nullptr;
    }
}

bool AccountSetupCommandLineManager::parseCommandlineOption(const QString &option, QStringListIterator &optionsIterator, QString &errorMessage)
{
    if (option == QStringLiteral("--apppassword")) {
        if (optionsIterator.hasNext() && !optionsIterator.peekNext().startsWith(QLatin1String("--"))) {
            _appPassword = optionsIterator.next();
            return true;
        } else {
            errorMessage = QStringLiteral("apppassword not specified");
        }
    } else if (option == QStringLiteral("--localdirpath")) {
        if (optionsIterator.hasNext() && !optionsIterator.peekNext().startsWith(QLatin1String("--"))) {
            _localDirPaths.append(optionsIterator.next());
            return true;
        } else {
            errorMessage = QStringLiteral("basedir not specified");
        }
    } else if (option == QStringLiteral("--remotedirpath")) {
        if (optionsIterator.hasNext() && !optionsIterator.peekNext().startsWith(QLatin1String("--"))) {
            _remoteDirPaths.append(optionsIterator.next());
            return true;
        } else {
            errorMessage = QStringLiteral("remotedir not specified");
        }
    } else if (option == QStringLiteral("--serverurl")) {
        if (optionsIterator.hasNext() && !optionsIterator.peekNext().startsWith(QLatin1String("--"))) {
            _serverUrl = optionsIterator.next();
            return true;
        } else {
            errorMessage = QStringLiteral("serverurl not specified");
        }
    } else if (option == QStringLiteral("--userid")) {
        if (optionsIterator.hasNext() && !optionsIterator.peekNext().startsWith(QLatin1String("--"))) {
            _userId = optionsIterator.next();
            return true;
        } else {
            errorMessage = QStringLiteral("userid not specified");
        }
    } else if (option == QLatin1String("--isvfsenabled")) {
        if (optionsIterator.hasNext() && !optionsIterator.peekNext().startsWith(QLatin1String("--"))) {
            _isVfsEnabled = optionsIterator.next().toInt() != 0;
            return true;
        } else {
            errorMessage = QStringLiteral("isvfsenabled not specified");
        }
    } 
    return false;
}

bool AccountSetupCommandLineManager::isCommandLineParsed() const
{
    return !_userId.isEmpty() && _serverUrl.isValid();
}

bool AccountSetupCommandLineManager::isVfsEnabled() const
{
    return _isVfsEnabled;
}

bool AccountSetupCommandLineManager::setupAccountFromCommandLine()
{
    const auto cleanUpState = [this] () -> void
    {
        _appPassword.clear();
        _userId.clear();
        _serverUrl.clear();
        _remoteDirPaths.clear();
        _localDirPaths.clear();
        _isVfsEnabled = true;
    };

    if (isCommandLineParsed()) {
        qCInfo(lcAccountSetupCommandLineManager) << QStringLiteral("Command line has been parsed and account setup parameters have been found. Attempting setup a new account %1...").arg(_userId);
        const auto accountSetupJob =
            new AccountSetupFromCommandLineJob(_appPassword, _userId, _serverUrl, _localDirPaths, _isVfsEnabled, _remoteDirPaths, parent());
        const auto result = accountSetupJob->handleAccountSetupFromCommandLine();
        cleanUpState();
        return result;
    } else {
        qCInfo(lcAccountSetupCommandLineManager) << QStringLiteral("No account setup parameters have been found, or they are invalid. Proceed with normal startup...");
        cleanUpState();
        return false;
    }
}

}
