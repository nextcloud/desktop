# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Fails when BINARY imports the MSVC C/C++ runtime or the Universal CRT.
# Usage: cmake -DBINARY=<path to dll> -P CheckStaticMsvcRuntime.cmake

if(NOT EXISTS "${BINARY}")
    message(FATAL_ERROR "Binary to check does not exist: ${BINARY}")
endif()

# Imported DLL names are stored as plain ASCII strings in the PE file.
file(STRINGS "${BINARY}" dll_names REGEX "\\.[dD][lL][lL]$")

if(NOT dll_names MATCHES "[kK][eE][rR][nN][eE][lL]32\\.")
    message(FATAL_ERROR "Could not find the imported DLL names in ${BINARY}")
endif()

set(runtime_dlls)
foreach(dll_name IN LISTS dll_names)
    string(TOLOWER "${dll_name}" dll_name_lower)
    if(dll_name_lower MATCHES "(msvcp|vcruntime|concrt|ucrtbase|api-ms-win-crt-)[^ ]*\\.dll$")
        list(APPEND runtime_dlls "${dll_name}")
    endif()
endforeach()

if(runtime_dlls)
    list(JOIN runtime_dlls "\n  - " formatted_runtime_dlls)
    message(FATAL_ERROR "${BINARY} must link the MSVC runtime statically but imports:\n  - ${formatted_runtime_dlls}")
endif()
