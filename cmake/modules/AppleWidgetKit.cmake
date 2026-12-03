# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# The macOS version the Swift parts of the client are compiled for.
#
#   widgetkit_swift_deployment_target(<output_var>)
#
# Follows the C and C++ compilers: CMAKE_OSX_DEPLOYMENT_TARGET, which CMake initialises from the
# MACOSX_DEPLOYMENT_TARGET environment variable, and otherwise the SDK version.
function(widgetkit_swift_deployment_target output_var)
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

# Check whether this build environment can build the sync status widget and its bridge.
#
#   check_widgetkit_requirements(<swift_source> <supported_var> <reason_var>)
#
# Sets <supported_var> to TRUE or FALSE and, when FALSE, <reason_var> to a sentence that says
# what is missing. <swift_source> is type-checked against the macOS SDK, which tells whether the
# SDK provides the WidgetKit API the client calls.
function(check_widgetkit_requirements swift_source supported_var reason_var)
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

    widgetkit_swift_deployment_target(_deployment_target)
    execute_process(
        COMMAND xcrun --sdk macosx swiftc -typecheck -parse-as-library -swift-version 6
            -target ${CMAKE_HOST_SYSTEM_PROCESSOR}-apple-macos${_deployment_target}
            ${swift_source}
        OUTPUT_QUIET
        ERROR_VARIABLE _typecheck_errors
        RESULT_VARIABLE _typecheck_result)
    if(NOT _typecheck_result EQUAL 0)
        string(REGEX MATCH "error: [^\n]*" _first_error "${_typecheck_errors}")
        set(${reason_var} "the macOS SDK does not provide the WidgetKit API it needs (${_first_error})" PARENT_SCOPE)
        return()
    endif()

    set(${supported_var} TRUE PARENT_SCOPE)
endfunction()
