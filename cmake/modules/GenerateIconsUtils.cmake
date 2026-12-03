# UPSTREAM our ECMAddAppIcon.cmake then require that version here
# SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: BSD-3-Clause
# find_package(ECM 1.7.0 REQUIRED NO_MODULE)
# list(APPEND CMAKE_MODULE_PATH ${ECM_MODULE_PATH})
include(ECMAddAppIcon)

# Adds a build step that renders <svg_path> to the square PNG file <png_path> of <size> pixels.
# A brand may provide a PNG file with the file name of <png_path> next to the SVG file, or in the optional directory
# <provided_dir>, which is then copied instead. It is used when APPLICATION_ICON_SET is "PNG" or <svg_path> does not exist.
function(add_png_from_svg svg_path size png_path)
  get_filename_component(png_dir "${png_path}" DIRECTORY)
  get_filename_component(png_name "${png_path}" NAME)
  get_filename_component(provided_dir "${svg_path}" DIRECTORY)

  if (ARGC GREATER 3)
    set(provided_dir "${ARGV3}")
  endif()

  set(provided_png "${provided_dir}/${png_name}")

  if ((APPLICATION_ICON_SET MATCHES "PNG" OR NOT EXISTS "${svg_path}") AND EXISTS "${provided_png}")
    add_custom_command(OUTPUT "${png_path}"
      COMMAND "${CMAKE_COMMAND}" -E copy "${provided_png}" "${png_path}"
      DEPENDS "${provided_png}"
      VERBATIM)
    return()
  endif()

  # The emulator is empty unless a cross build runs the tool through one.
  set(svg_to_png_command ${CMAKE_CROSSCOMPILING_EMULATOR} $<TARGET_FILE:svgtopng>)

  if (CMAKE_HOST_WIN32)
    # Windows has no run path: the tool finds the Qt libraries through PATH only.
    set(svg_to_png_command "${CMAKE_COMMAND}" -E env --modify "PATH=path_list_prepend:$<TARGET_FILE_DIR:Qt6::Core>" ${svg_to_png_command})
  endif()

  # Makefile generators do not create the directory of an output file.
  add_custom_command(OUTPUT "${png_path}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${png_dir}"
    COMMAND ${svg_to_png_command} ${size} "${svg_path}" "${png_path}"
    DEPENDS "${svg_path}" svgtopng
    VERBATIM)
endfunction()
