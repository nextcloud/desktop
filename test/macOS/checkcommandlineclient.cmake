# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

if(NOT EXISTS "${APP_EXECUTABLE}")
    message(FATAL_ERROR "Missing app executable '${APP_EXECUTABLE}', build the bundle first")
endif()

if(EXPECT_COMMAND_LINE_CLIENT AND NOT EXISTS "${COMMAND_LINE_CLIENT}")
    message(FATAL_ERROR "Missing '${COMMAND_LINE_CLIENT}' in a build with the command-line client")
elseif(NOT EXPECT_COMMAND_LINE_CLIENT AND EXISTS "${COMMAND_LINE_CLIENT}")
    message(FATAL_ERROR "Unexpected '${COMMAND_LINE_CLIENT}' in a build without the command-line client")
endif()
