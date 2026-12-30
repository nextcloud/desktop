# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# An absolute RPATH can let the client start with libraries from the build tree.
set(ENV{DYLD_PRINT_LIBRARIES} 1)
set(launch_timeout_seconds 30)
execute_process(
    COMMAND
        "${CLIENT}"
        --version
    TIMEOUT ${launch_timeout_seconds}
    RESULT_VARIABLE result
    OUTPUT_QUIET
    ERROR_VARIABLE libraries
)
if(NOT result STREQUAL "0")
    message(FATAL_ERROR "'${CLIENT} --version' failed (${result}): ${libraries}")
endif()

get_filename_component(frameworks_path "${FRAMEWORKS}" REALPATH)
foreach(library IN ITEMS "${SYNC_LIBRARY}" "${CSYNC_LIBRARY}")
    string(FIND "${libraries}" "${frameworks_path}/${library}" position)
    if(position EQUAL -1)
        message(FATAL_ERROR "'${CLIENT}' did not load '${frameworks_path}/${library}'")
    endif()
endforeach()
