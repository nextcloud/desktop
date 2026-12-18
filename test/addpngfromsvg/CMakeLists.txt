# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Builds icons a brand provides as PNG files, as Brander does: the Windows start menu tiles without an SVG file,
# and the application icon next to its SVG file. The build fails when add_png_from_svg does not copy them.
cmake_minimum_required(VERSION 3.16)
project(AddPngFromSvgTest NONE)

list(APPEND CMAKE_MODULE_PATH "${NEXTCLOUD_SOURCE_DIR}/cmake/modules")
include(GenerateIconsUtils)

set(APPLICATION_ICON_SET "SVG")
set(provided_png "${NEXTCLOUD_SOURCE_DIR}/theme/cfapishellext_custom_states/24-0-locked.png")
set(brand_dir "${CMAKE_CURRENT_BINARY_DIR}/brand")
set(output_dir "${CMAKE_CURRENT_BINARY_DIR}/output")
set(checks)

file(WRITE "${brand_dir}/with-svg/Brand-icon.svg" "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 1 1\"/>\n")

foreach(case IN ITEMS without-svg with-svg)
  configure_file("${provided_png}" "${brand_dir}/${case}/70-Brand-icon.png" COPYONLY)
  add_png_from_svg("${brand_dir}/${case}/Brand-icon.svg" 70 "${output_dir}/${case}/70-Brand-icon.png")
  add_custom_command(OUTPUT "${output_dir}/${case}.checked"
    COMMAND "${CMAKE_COMMAND}" -E compare_files "${provided_png}" "${output_dir}/${case}/70-Brand-icon.png"
    COMMAND "${CMAKE_COMMAND}" -E touch "${output_dir}/${case}.checked"
    DEPENDS "${output_dir}/${case}/70-Brand-icon.png"
    VERBATIM)
  list(APPEND checks "${output_dir}/${case}.checked")
endforeach()

add_custom_target(check ALL DEPENDS ${checks})
