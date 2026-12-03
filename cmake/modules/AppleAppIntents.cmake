# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Check whether this build environment can build App Intents.
#
#   check_app_intents_requirements(<supported_var> <reason_var>)
#
# Sets <supported_var> to TRUE or FALSE and, when FALSE, <reason_var> to a sentence that says
# what is missing. Also caches the path of `appintentsmetadataprocessor` once found.
function(check_app_intents_requirements supported_var reason_var)
    set(${supported_var} FALSE PARENT_SCOPE)

    # Swift_COMPILATION_MODE needs policy CMP0157.
    if(NOT POLICY CMP0157)
        set(${reason_var} "they need CMake 3.29 or newer" PARENT_SCOPE)
        return()
    endif()

    # Swift compiles one architecture per invocation.
    list(LENGTH CMAKE_OSX_ARCHITECTURES _architecture_count)
    if(_architecture_count GREATER 1)
        set(${reason_var} "they can only be built for one architecture at a time, not for ${CMAKE_OSX_ARCHITECTURES}" PARENT_SCOPE)
        return()
    endif()

    execute_process(
        COMMAND xcrun --find swiftc
        OUTPUT_QUIET
        ERROR_QUIET
        RESULT_VARIABLE _swiftc_lookup)
    if(NOT _swiftc_lookup EQUAL 0)
        set(${reason_var} "no Swift compiler was found" PARENT_SCOPE)
        return()
    endif()

    # The processor ships with Xcode only, not with the Command Line Tools.
    if(NOT EXISTS "${APP_INTENTS_METADATA_PROCESSOR}")
        execute_process(
            COMMAND xcrun --find appintentsmetadataprocessor
            OUTPUT_VARIABLE _processor_path
            OUTPUT_STRIP_TRAILING_WHITESPACE
            RESULT_VARIABLE _processor_lookup
            ERROR_QUIET)
        if(NOT _processor_lookup EQUAL 0 OR NOT EXISTS "${_processor_path}")
            set(${reason_var} "appintentsmetadataprocessor was not found, which comes with Xcode" PARENT_SCOPE)
            return()
        endif()
        set(APP_INTENTS_METADATA_PROCESSOR "${_processor_path}" CACHE FILEPATH "Apple App Intents metadata processor" FORCE)
    endif()

    set(${supported_var} TRUE PARENT_SCOPE)
endfunction()

# Build the App Intents of an object library of Swift sources into a macOS app bundle target,
# and add the Metadata.appintents directory through which the system discovers them.
#
#   add_app_intents(<target> <library>)
#
# This is what Xcode does for an app target in its "Extract App Intents Metadata" build phase,
# whose command line is specified in AppIntentsMetadata.xcspec of the open-source Swift Build:
# the Swift compiler records the compile-time values of every type that conforms to one of the
# App Intents protocols, and appintentsmetadataprocessor turns them into the metadata.
#
# Only call it when check_app_intents_requirements() succeeded. The library needs its
# Swift_MODULE_NAME set. Swift must be enabled with policy CMP0157 set to NEW, for
# Swift_COMPILATION_MODE.
function(add_app_intents target library)
    get_target_property(_module_name ${library} Swift_MODULE_NAME)
    get_target_property(_library_sources ${library} SOURCES)
    get_target_property(_library_source_dir ${library} SOURCE_DIR)

    set(_work_dir "${CMAKE_CURRENT_BINARY_DIR}/${library}")
    set(_const_values "${_work_dir}/${_module_name}.swiftconstvalues")
    set(_protocols "${_work_dir}/const_extract_protocols.json")
    set(_source_list "${_work_dir}/sources.txt")
    set(_const_values_list "${_work_dir}/const_values.txt")
    set(_metadata_dir "${_work_dir}/Metadata.appintents")
    set(_metadata_files "${_metadata_dir}/extract.actionsdata" "${_metadata_dir}/version.json")

    set(_architecture ${CMAKE_OSX_ARCHITECTURES})
    if(NOT _architecture)
        set(_architecture ${CMAKE_HOST_SYSTEM_PROCESSOR})
    endif()
    # Follow the C and C++ compilers when no deployment target is configured.
    set(_deployment_target "${CMAKE_OSX_DEPLOYMENT_TARGET}")
    if(NOT _deployment_target)
        set(_deployment_target "$ENV{MACOSX_DEPLOYMENT_TARGET}")
    endif()
    if(NOT _deployment_target)
        execute_process(
            COMMAND xcrun --sdk macosx --show-sdk-version
            OUTPUT_VARIABLE _deployment_target
            OUTPUT_STRIP_TRAILING_WHITESPACE)
    endif()
    set(_target_triple "${_architecture}-apple-macos${_deployment_target}")

    # The protocols whose conformances Xcode extracts by default (SWIFT_EMIT_CONST_VALUE_PROTOCOLS).
    set(_protocol_names
        AppIntent EntityQuery AppEntity TransientEntity AppEnum AppShortcutProviding
        AppShortcutsProvider AnyResolverProviding AppIntentsPackage DynamicOptionsProvider
        _IntentValueRepresentable _AssistantIntentsProvider _GenerativeFunctionExtractable
        IntentValueQuery Resolver)
    list(JOIN _protocol_names "\", \"" _protocols_json)
    file(WRITE "${_protocols}" "[\"${_protocols_json}\"]\n")

    set(_absolute_sources "")
    foreach(_source IN LISTS _library_sources)
        get_filename_component(_absolute_source "${_source}" ABSOLUTE BASE_DIR "${_library_source_dir}")
        list(APPEND _absolute_sources "${_absolute_source}")
    endforeach()
    list(JOIN _absolute_sources "\n" _source_list_content)
    file(WRITE "${_source_list}" "${_source_list_content}\n")
    file(WRITE "${_const_values_list}" "${_const_values}\n")

    set_target_properties(${library} PROPERTIES
        Swift_LANGUAGE_VERSION 6
        # One compiler invocation for the whole module, which is what writes a single
        # const values file for all sources.
        Swift_COMPILATION_MODE wholemodule
        AUTOMOC OFF
        AUTOUIC OFF
        AUTORCC OFF)
    target_compile_options(${library} PRIVATE
        "SHELL:-target ${_target_triple}"
        "SHELL:-emit-const-values-path ${_const_values}"
        "SHELL:-Xfrontend -const-gather-protocols-file -Xfrontend ${_protocols}")

    execute_process(
        COMMAND xcodebuild -version
        OUTPUT_VARIABLE _xcode_version_output
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET)
    string(REGEX MATCH "Build version ([0-9A-Za-z]+)" _ "${_xcode_version_output}")
    set(_xcode_build_version "${CMAKE_MATCH_1}")

    set(_sdk_root "${CMAKE_OSX_SYSROOT}")
    if(NOT IS_ABSOLUTE "${_sdk_root}")
        execute_process(
            COMMAND xcrun --sdk macosx --show-sdk-path
            OUTPUT_VARIABLE _sdk_root
            OUTPUT_STRIP_TRAILING_WHITESPACE)
    endif()

    # The processor lives in <toolchain>/usr/bin.
    get_filename_component(_toolchain_dir "${APP_INTENTS_METADATA_PROCESSOR}" DIRECTORY)
    get_filename_component(_toolchain_dir "${_toolchain_dir}/../.." ABSOLUTE)

    # Keep linking with the C++ compiler, which applies the deployment target and all flags of
    # the target as before. The Swift objects name the libraries they need themselves; these
    # are the directories of the Swift runtime and of its static back-deployment libraries.
    target_link_libraries(${target} PRIVATE ${library})
    set_target_properties(${target} PROPERTIES LINKER_LANGUAGE CXX)
    target_link_options(${target} PRIVATE
        "-L${_sdk_root}/usr/lib/swift"
        "-L${_toolchain_dir}/usr/lib/swift/macosx")

    add_custom_command(
        OUTPUT ${_metadata_files}
        COMMAND "${APP_INTENTS_METADATA_PROCESSOR}"
                --toolchain-dir "${_toolchain_dir}"
                --module-name "${_module_name}"
                --sdk-root "${_sdk_root}"
                --xcode-version "${_xcode_build_version}"
                --platform-family macOS
                --deployment-target "${_deployment_target}"
                --bundle-identifier "${APPLICATION_REV_DOMAIN}"
                --target-triple "${_target_triple}"
                --source-file-list "${_source_list}"
                --swift-const-vals-list "${_const_values_list}"
                --deployment-aware-processing
                --output "${_work_dir}"
        DEPENDS $<TARGET_OBJECTS:${library}> ${_absolute_sources}
        COMMENT "Extracting App Intents metadata for ${target}"
        VERBATIM)

    set_source_files_properties(${_metadata_files} PROPERTIES
        MACOSX_PACKAGE_LOCATION Resources/Metadata.appintents
        GENERATED TRUE)
    target_sources(${target} PRIVATE ${_metadata_files})
endfunction()
