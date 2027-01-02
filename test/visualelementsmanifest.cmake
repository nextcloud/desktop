# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

if(NOT DEFINED MANIFEST OR NOT DEFINED ICON_NAME)
    message(FATAL_ERROR "MANIFEST and ICON_NAME must be defined")
endif()

file(READ "${MANIFEST}" manifest_content)

foreach(size IN ITEMS 70 150)
    set(expected "Square${size}x${size}Logo=\"visualelements\\${size}-${ICON_NAME}-w10startmenu.png\"")
    string(FIND "${manifest_content}" "${expected}" found_position)
    if(found_position EQUAL -1)
        message(FATAL_ERROR "Manifest does not reference the generated icon: ${expected}")
    endif()
endforeach()
