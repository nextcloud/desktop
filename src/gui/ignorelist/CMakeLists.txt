# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

target_sources(nextcloudCore PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/ignorelisteditor.h
    ${CMAKE_CURRENT_SOURCE_DIR}/ignorelisteditor.cpp
    ${CMAKE_CURRENT_SOURCE_DIR}/ignorelisteditor.ui
    ${CMAKE_CURRENT_SOURCE_DIR}/ignorelisttablewidget.h
    ${CMAKE_CURRENT_SOURCE_DIR}/ignorelisttablewidget.cpp
    ${CMAKE_CURRENT_SOURCE_DIR}/ignorelisttablewidget.ui
)
