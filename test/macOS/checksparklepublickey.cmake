# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

execute_process(
    COMMAND /usr/bin/plutil -extract SUPublicEDKey raw -expect string -n "${INFO_PLIST}"
    OUTPUT_VARIABLE public_key
    RESULT_VARIABLE result
)
if(NOT result STREQUAL "0" OR NOT public_key STREQUAL EXPECTED_PUBLIC_KEY)
    message(FATAL_ERROR "Expected SUPublicEDKey '${EXPECTED_PUBLIC_KEY}' in '${INFO_PLIST}', got '${public_key}'")
endif()
