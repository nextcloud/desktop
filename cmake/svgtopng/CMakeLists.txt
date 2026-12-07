# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

find_package(Qt6 REQUIRED COMPONENTS Gui Svg)

add_executable(svgtopng main.cpp)
target_link_libraries(svgtopng PRIVATE Qt6::Gui Qt6::Svg)
