# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Swift conditional compilation flags take no values, and these sources need none of the
# client-wide definitions.
set_property(DIRECTORY PROPERTY COMPILE_DEFINITIONS "")

add_library(nextcloudAppIntents OBJECT
    GetSyncStatusIntent.swift
    PauseSyncIntent.swift
    ResumeSyncIntent.swift
    SyncFocusFilter.swift
    SyncShortcuts.swift)
set_target_properties(nextcloudAppIntents PROPERTIES Swift_MODULE_NAME NextcloudAppIntents)
target_compile_options(nextcloudAppIntents PRIVATE
    "SHELL:-Xcc -fmodule-map-file=${CMAKE_CURRENT_SOURCE_DIR}/module.modulemap")
