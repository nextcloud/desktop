# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

execute_process(
    COMMAND /usr/bin/plutil -lint "${INFO_PLIST}"
    OUTPUT_VARIABLE lint_output
    ERROR_VARIABLE lint_output
    RESULT_VARIABLE result
)
if(NOT result STREQUAL "0")
    message(FATAL_ERROR "Invalid '${INFO_PLIST}': ${lint_output}")
endif()

foreach(key IN ITEMS SUShowReleaseNotes SUPublicDSAKeyFile SUPublicEDKey SUEnableInstallerLauncherService)
    execute_process(
        COMMAND /usr/bin/plutil -extract ${key} raw "${INFO_PLIST}"
        OUTPUT_QUIET
        ERROR_QUIET
        RESULT_VARIABLE result
    )
    if(EXPECT_SPARKLE_KEYS AND NOT result STREQUAL "0")
        message(FATAL_ERROR "Missing ${key} in '${INFO_PLIST}' of a build with the updater")
    elseif(NOT EXPECT_SPARKLE_KEYS AND result STREQUAL "0")
        message(FATAL_ERROR "Unexpected ${key} in '${INFO_PLIST}' of a build without the updater")
    endif()
endforeach()
