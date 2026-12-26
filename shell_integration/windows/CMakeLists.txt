# SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
# SPDX-FileCopyrightText: 2018 ownCloud GmbH
# SPDX-License-Identifier: GPL-2.0-or-later

# These DLLs are loaded into arbitrary host processes, which may ship an older, incompatible MSVC runtime.
# Use static runtime for all subdirectories
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

include_directories(
    ${CMAKE_CURRENT_BINARY_DIR}
)
configure_file(WinShellExtConstants.h.in ${CMAKE_CURRENT_BINARY_DIR}/WinShellExtConstants.h)

add_subdirectory(NCContextMenu)
add_subdirectory(NCOverlays)
add_subdirectory(NCUtil)

if(BUILD_WIN_MSI)
    configure_file(WinShellExt.wxs.in ${CMAKE_CURRENT_BINARY_DIR}/WinShellExt.wxs)

    install(FILES
        ${CMAKE_CURRENT_BINARY_DIR}/WinShellExt.wxs
        DESTINATION msi/
    )
endif()
