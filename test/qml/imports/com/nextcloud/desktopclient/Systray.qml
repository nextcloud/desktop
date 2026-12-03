/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

pragma Singleton

import QtQml

QtObject {
    function createResolveConflictsDialog(conflicts) {}
    function destroyDialog(dialog) {}
    function openSettingsForSandboxReapproval() {}
    function presentFileActionsViewInSystray(path) {}
    function presentShareViewInTray(path) {}
}
