// SPDX-FileCopyrightText: Nextcloud GmbH
// SPDX-FileCopyrightText: 2024 Claudio Cambra
// SPDX-FileCopyrightText: 2025 Iva Horn
// SPDX-License-Identifier: GPL-2.0-or-later

func requireCommand(_ command: String) async throws {
    guard await commandExists(command) else {
        throw MacCrafterError.environmentError("Required command '\(command)' was not found in PATH. Install it or update PATH before continuing.")
    }
}
