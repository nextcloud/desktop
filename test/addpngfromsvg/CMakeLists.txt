# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Builds the icons a brand provides as PNG files without an SVG file, as Brander does for the Windows start menu tiles.
# The build fails when add_png_from_svg does not copy them.
cmake_minimum_required(VERSION 3.16)
project(AddPngFromSvgTest NONE)

list(APPEND CMAKE_MODULE_PATH "${NEXTCLOUD_SOURCE_DIR}/cmake/modules")
include(GenerateIconsUtils)

set(provided_png "${NEXTCLOUD_SOURCE_DIR}/theme/cfapishellext_custom_states/24-0-locked.png")
set(brand_dir "${CMAKE_CURRENT_BINARY_DIR}/brand")
set(output_dir "${CMAKE_CURRENT_BINARY_DIR}/output")
set(checks)

foreach(APPLICATION_ICON_SET IN ITEMS SVG PNG)
  configure_file("${provided_png}" "${brand_dir}/${APPLICATION_ICON_SET}/70-Brand-w10startmenu.png" COPYONLY)
  add_png_from_svg("${brand_dir}/${APPLICATION_ICON_SET}/Brand-w10startmenu.svg" 70 "${output_dir}/${APPLICATION_ICON_SET}/70-Brand-w10startmenu.png")
  add_custom_command(OUTPUT "${output_dir}/${APPLICATION_ICON_SET}.checked"
    COMMAND "${CMAKE_COMMAND}" -E compare_files "${provided_png}" "${output_dir}/${APPLICATION_ICON_SET}/70-Brand-w10startmenu.png"
    COMMAND "${CMAKE_COMMAND}" -E touch "${output_dir}/${APPLICATION_ICON_SET}.checked"
    DEPENDS "${output_dir}/${APPLICATION_ICON_SET}/70-Brand-w10startmenu.png"
    VERBATIM)
  list(APPEND checks "${output_dir}/${APPLICATION_ICON_SET}.checked")
endforeach()

add_custom_target(check ALL DEPENDS ${checks})
