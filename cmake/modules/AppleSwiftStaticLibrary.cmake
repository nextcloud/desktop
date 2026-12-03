# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Swift code linked into the client, built with swiftc directly so that the C++ toolchain keeps
# linking the client and universal builds work (Swift compiles one architecture at a time).

# The macOS version the Swift parts of the client are compiled for.
#
#   apple_swift_deployment_target(<output_var>)
#
# Follows the C and C++ compilers: CMAKE_OSX_DEPLOYMENT_TARGET, which CMake initialises from the
# MACOSX_DEPLOYMENT_TARGET environment variable, and otherwise the SDK version.
function(apple_swift_deployment_target output_var)
    set(_deployment_target "${CMAKE_OSX_DEPLOYMENT_TARGET}")
    if(NOT _deployment_target)
        execute_process(
            COMMAND xcrun --sdk macosx --show-sdk-version
            OUTPUT_VARIABLE _deployment_target
            OUTPUT_STRIP_TRAILING_WHITESPACE
            ERROR_QUIET)
    endif()
    set(${output_var} "${_deployment_target}" PARENT_SCOPE)
endfunction()

# Check whether this build environment can compile Swift sources.
#
#   check_apple_swift_sources(<supported_var> <reason_var> <source>...)
#
# Sets <supported_var> to TRUE or FALSE and, when FALSE, <reason_var> to a sentence that says
# what is missing. The sources are type-checked against the macOS SDK, which tells whether the
# Swift compiler and the SDK provide everything they use.
function(check_apple_swift_sources supported_var reason_var)
    set(${supported_var} FALSE PARENT_SCOPE)

    execute_process(
        COMMAND xcrun --sdk macosx --find swiftc
        OUTPUT_QUIET
        ERROR_QUIET
        RESULT_VARIABLE _swiftc_lookup)
    if(NOT _swiftc_lookup EQUAL 0)
        set(${reason_var} "no Swift compiler was found" PARENT_SCOPE)
        return()
    endif()

    apple_swift_deployment_target(_deployment_target)
    execute_process(
        COMMAND xcrun --sdk macosx swiftc -typecheck -parse-as-library -swift-version 6
            -target ${CMAKE_HOST_SYSTEM_PROCESSOR}-apple-macos${_deployment_target}
            ${ARGN}
        OUTPUT_QUIET
        ERROR_VARIABLE _typecheck_errors
        RESULT_VARIABLE _typecheck_result)
    if(NOT _typecheck_result EQUAL 0)
        string(REGEX MATCH "error: [^\n]*" _first_error "${_typecheck_errors}")
        set(${reason_var} "the Swift compiler or the macOS SDK cannot build it (${_first_error})" PARENT_SCOPE)
        return()
    endif()

    set(${supported_var} TRUE PARENT_SCOPE)
endfunction()

# Build Swift sources into a static library for every architecture of the build.
#
#   add_apple_swift_static_library(<target> MODULE_NAME <name> SOURCES <source>...)
#
# Creates the imported static library <target>. Linking it adds the Swift runtime's library
# directories and the include directory of the generated Objective-C header <name>-Swift.h,
# which declares the module's @objc classes and @_cdecl functions for Objective-C++ callers.
function(add_apple_swift_static_library target)
    cmake_parse_arguments(PARSE_ARGV 1 _swift "" "MODULE_NAME" "SOURCES")

    set(_work_dir ${CMAKE_CURRENT_BINARY_DIR}/${target}-swift)
    set(_library ${_work_dir}/lib${target}.a)
    set(_header ${_work_dir}/include/${_swift_MODULE_NAME}-Swift.h)
    list(TRANSFORM _swift_SOURCES PREPEND ${CMAKE_CURRENT_SOURCE_DIR}/ REGEX "^[^/]")
    # Imported targets must name existing include directories.
    file(MAKE_DIRECTORY ${_work_dir}/include)

    apple_swift_deployment_target(_deployment_target)
    set(_architectures ${CMAKE_OSX_ARCHITECTURES})
    if(NOT _architectures)
        set(_architectures ${CMAKE_HOST_SYSTEM_PROCESSOR})
    endif()

    set(_slices)
    foreach(_architecture IN LISTS _architectures)
        set(_slice ${_work_dir}/${_architecture}/lib${target}.a)
        set(_outputs ${_slice})
        set(_header_options)
        # The header is the same for every architecture; the first slice writes it.
        if(NOT _slices)
            list(APPEND _outputs ${_header})
            set(_header_options -emit-objc-header -emit-objc-header-path ${_header})
        endif()
        add_custom_command(OUTPUT ${_outputs}
            COMMAND ${CMAKE_COMMAND} -E make_directory ${_work_dir}/${_architecture}
            COMMAND xcrun --sdk macosx swiftc
                -parse-as-library -O -wmo -swift-version 6
                -module-name ${_swift_MODULE_NAME}
                -target ${_architecture}-apple-macos${_deployment_target}
                -emit-library -static -o ${_slice}
                ${_header_options}
                ${_swift_SOURCES}
            DEPENDS ${_swift_SOURCES}
            COMMENT "Compiling the Swift module ${_swift_MODULE_NAME} for ${_architecture}"
            VERBATIM)
        list(APPEND _slices ${_slice})
    endforeach()

    add_custom_command(OUTPUT ${_library}
        COMMAND lipo -create -output ${_library} ${_slices}
        DEPENDS ${_slices}
        VERBATIM)
    add_custom_target(${target}_swift DEPENDS ${_library} ${_header})

    # The Swift objects name the libraries they need themselves: the Swift runtime, which ships
    # with macOS, and for older deployment targets the toolchain's static compatibility libraries.
    execute_process(
        COMMAND xcrun --sdk macosx --find swiftc
        OUTPUT_VARIABLE _swiftc
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET)
    get_filename_component(_toolchain_dir "${_swiftc}/../.." ABSOLUTE)

    # Imported, so that CMake keeps linking with the C++ toolchain instead of switching to swiftc.
    add_library(${target} STATIC IMPORTED GLOBAL)
    set_target_properties(${target} PROPERTIES
        IMPORTED_LOCATION ${_library}
        INTERFACE_INCLUDE_DIRECTORIES ${_work_dir}/include
        INTERFACE_LINK_DIRECTORIES "/usr/lib/swift;${_toolchain_dir}/lib/swift/macosx")
    add_dependencies(${target} ${target}_swift)
endfunction()
