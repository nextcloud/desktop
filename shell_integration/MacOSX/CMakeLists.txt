# SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
# SPDX-FileCopyrightText: 2014 ownCloud GmbH
# SPDX-License-Identifier: GPL-2.0-or-later
if(APPLE)
    if(MACOS_USE_ICON_COMPOSER)
        set(OC_OEM_SHARE_ICNS "${CMAKE_BINARY_DIR}/src/gui/AppIconCompiled/AppIcon.icns")
    else()
        set(OC_OEM_SHARE_ICNS "${CMAKE_BINARY_DIR}/src/gui/${APPLICATION_ICON_NAME}.icns")
    endif()

    if (NEXTCLOUD_DEV)
        set(XCODE_TARGET_CONFIGURATION "Debug")
    else()
        set(XCODE_TARGET_CONFIGURATION "Release")
    endif()

    # The bundle identifier and application group need to have compatible values with the client
    # to be able to open a Mach port across the extension's sandbox boundary.
    # Pass the info through the xcodebuild command line and make sure that the project uses
    # those user-defined settings to build the plist.
    #
    # DEVELOPMENT_TEAM has to be passed explicitly: the extension derives its
    # NCApplicationGroupIdentifier from it, and without it the Xcode project falls back to the
    # hardcoded default in Build.xcconfig. A branded build signed by a different team would
    # then point the extension at an app group it does not own, while the client — which takes
    # the team from CMake — points at the right one, and the two could never reach each other.

    # COMPILER_INDEX_STORE_ENABLE has to be forced off so the Realm package builds: the scheme
    # exports its index store settings but not INDEX_DATA_STORE_DIR, so clang gets a valueless
    # -index-store-path that eats realm-core's include path ('realm/array.hpp' not found).

    # The login item that vends the FinderSync XPC endpoint.
    #
    # Named once: the Xcode target name is also the built wrapper name and, via
    # PRODUCT_NAME, the last component of the bundle identifier assembled below.
    set(OSX_FINDERSYNC_BROKER_TARGET "FinderSyncBroker")

    # All extension targets are built in a single xcodebuild invocation. Every additional
    # invocation pays several seconds of startup, package resolution and target graph setup
    # even when nothing changed, and separate invocations driving the same .xcodeproj with the
    # same SYMROOT race on the shared build database, which is why they were serialized
    # artificially before.
    set(OSX_XCODEBUILD_TARGET_ARGS -target FinderSyncExt -target ${OSX_FINDERSYNC_BROKER_TARGET})

    if (BUILD_FILE_PROVIDER_MODULE)
        list(APPEND OSX_XCODEBUILD_TARGET_ARGS -target FileProviderExt -target FileProviderUIExt)
    endif()

    # The xcodebuild invocation is a custom command with a stamp OUTPUT instead of an
    # always-running custom target: ninja skips it entirely on warm builds where no input
    # changed. A custom target re-runs on every ninja invocation, and craft runs ninja
    # twice per build (build, then install), so each warm build paid the xcodebuild
    # startup twice. The stamp lives in SYMROOT, so wiping SYMROOT also invalidates it.
    set(OSX_XCODEBUILD_STAMP ${CMAKE_CURRENT_BINARY_DIR}/.mac_overlayplugin.stamp)

    # Everything the Xcode project can reference, minus generated build output and
    # per-user Xcode state (which changes on every Xcode open and would keep the stamp
    # permanently stale). CONFIGURE_DEPENDS re-globs at build time, so added and removed
    # files invalidate the stamp even without a project.pbxproj edit (synchronized groups
    # pick up new files silently). The icon artwork referenced via relative paths outside
    # MacOSX/ and the generated app icon are inputs as well.
    file(GLOB_RECURSE OSX_XCODEBUILD_INPUTS CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/shell_integration/MacOSX/*")
    list(FILTER OSX_XCODEBUILD_INPUTS EXCLUDE REGEX "(/\\.build/|/build/|/\\.swiftpm/|/xcuserdata/|\\.xcuserstate$|/DS_Store$)")
    file(GLOB_RECURSE OSX_XCODEBUILD_ICON_INPUTS CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/shell_integration/icons/*")
    list(APPEND OSX_XCODEBUILD_INPUTS ${OSX_XCODEBUILD_ICON_INPUTS} ${OC_OEM_SHARE_ICNS} ${CMAKE_CURRENT_SOURCE_DIR}/CMakeLists.txt)

    # The concrete bundle products the install rules below consume. Declared as byproducts so
    # that a product missing from SYMROOT while the stamp is still current re-triggers the
    # xcodebuild instead of failing later in install(DIRECTORY).
    set(OSX_XCODEBUILD_BYPRODUCTS
        ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION}/FinderSyncExt.appex
        ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION}/${OSX_FINDERSYNC_BROKER_TARGET}.app)

    if (BUILD_FILE_PROVIDER_MODULE)
        list(APPEND OSX_XCODEBUILD_BYPRODUCTS
            ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION}/FileProviderExt.appex
            ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION}/FileProviderUIExt.appex)
    endif()

    add_custom_command(
        OUTPUT ${OSX_XCODEBUILD_STAMP}
        BYPRODUCTS ${OSX_XCODEBUILD_BYPRODUCTS}
        COMMAND xcodebuild
        ARCHS=${CMAKE_OSX_ARCHITECTURES}
        ONLY_ACTIVE_ARCH=NO
        -project ${CMAKE_SOURCE_DIR}/shell_integration/MacOSX/NextcloudIntegration/NextcloudIntegration.xcodeproj
        ${OSX_XCODEBUILD_TARGET_ARGS}
        -configuration ${XCODE_TARGET_CONFIGURATION}
        "SYMROOT=${CMAKE_CURRENT_BINARY_DIR}"
        "COMPILER_INDEX_STORE_ENABLE=NO"
        "MARKETING_VERSION=${MIRALL_VERSION}"
        "CURRENT_PROJECT_VERSION=${MIRALL_VERSION_BUILD}"
        "OC_OEM_SHARE_ICNS=${OC_OEM_SHARE_ICNS}"
        "OC_APPLICATION_EXECUTABLE_NAME=${APPLICATION_EXECUTABLE}"
        "OC_APPLICATION_VENDOR=${APPLICATION_VENDOR}"
        "OC_APPLICATION_NAME=${APPLICATION_NAME}"
        "OC_APPLICATION_REV_DOMAIN=${APPLICATION_REV_DOMAIN}"
        "DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM}"
        COMMAND ${CMAKE_COMMAND} -E touch ${OSX_XCODEBUILD_STAMP}
        DEPENDS ${OSX_XCODEBUILD_INPUTS}
        COMMENT building macOS shell integration extensions
        VERBATIM)

    add_custom_target(mac_overlayplugin ALL DEPENDS ${OSX_XCODEBUILD_STAMP})

    # Aliases for the per-extension target names, so references to them keep working.
    add_custom_target(mac_findersyncbroker DEPENDS mac_overlayplugin)

    if (BUILD_FILE_PROVIDER_MODULE)
        add_custom_target(mac_fileproviderplugin DEPENDS mac_overlayplugin)
        add_custom_target(mac_fileprovideruiplugin DEPENDS mac_overlayplugin)
    endif()

    add_dependencies(mac_overlayplugin nextcloud) # for the ownCloud.icns to be generated

    if (BUILD_OWNCLOUD_OSX_BUNDLE)
        # Set debug entitlements conditionally based on build type
        if(CMAKE_BUILD_TYPE STREQUAL "Debug")
            set(DEBUG_ENTITLEMENTS "\t<key>com.apple.security.get-task-allow</key>\n\t<true/>")
        else()
            set(DEBUG_ENTITLEMENTS "")
        endif()
        
        # install(DIRECTORY) merges into an existing destination and keeps files that no
        # longer exist in the source, so a bundle installed by a previous build would leak
        # stale files into the app. Remove the destination bundle first so the installed
        # bundle exactly mirrors the one in SYMROOT.
        function(install_shell_integration_bundle source destination)
            # \${CMAKE_INSTALL_PREFIX} stays unexpanded here and is resolved when the install
            # script runs, so the removal targets the same prefix the install(DIRECTORY)
            # below writes to (cmake --install --prefix), not the configure-time prefix.
            install(CODE "file(REMOVE_RECURSE \"\$ENV{DESTDIR}\${CMAKE_INSTALL_PREFIX}/${destination}\")")
            if(source MATCHES "/$")
                # Trailing slash: install the bundle's contents into the destination wrapper.
                install(DIRECTORY ${source} DESTINATION ${destination} USE_SOURCE_PERMISSIONS)
            else()
                get_filename_component(destination_dir "${destination}" DIRECTORY)
                install(DIRECTORY ${source} DESTINATION ${destination_dir} USE_SOURCE_PERMISSIONS)
            endif()
        endfunction()

        set(OSX_PLUGINS_BINARY_DIR ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION})
        set(OSX_PLUGINS_INSTALL_DIR ${OWNCLOUD_OSX_BUNDLE}/Contents/PlugIns)

        configure_file(FinderSyncExt.entitlements.cmake ${CMAKE_CURRENT_BINARY_DIR}/FinderSyncExt.entitlements)

        install_shell_integration_bundle(${OSX_PLUGINS_BINARY_DIR}/FinderSyncExt.appex
            ${OSX_PLUGINS_INSTALL_DIR}/FinderSyncExt.appex)

        # HACK: Launch Services expects there to be a Library folder within the FinderSyncExt.appex.
        install(DIRECTORY DESTINATION ${OSX_PLUGINS_INSTALL_DIR}/FinderSyncExt.appex/Contents/Library)

        # A Service Management login item must live in Contents/Library/LoginItems and its
        # wrapper filename must equal its bundle identifier, which is also the Mach service
        # name it vends. Xcode builds it as plain FinderSyncBroker.app so that no build setting
        # has to contain dots (they would break PRODUCT_MODULE_NAME for Swift), so the rename
        # happens here, where the branding variables live. The trailing slash on the source
        # installs the bundle's *contents* into the renamed wrapper.
        #
        # Mirrors PRODUCT_BUNDLE_IDENTIFIER of the FinderSyncBroker Xcode target, which is
        # $(DEVELOPMENT_TEAM).$(OC_APPLICATION_REV_DOMAIN).$(PRODUCT_NAME:rfc1034identifier).
        # Unlike its sibling extensions the identifier carries the team prefix, because launchd
        # synthesizes the login item's Mach service name from it and that name has to fall inside
        # the app group prefix for the sandboxed client and extension to look it up without a
        # temporary-exception entitlement. testfindersyncbrokeridentity asserts the agreement.
        set(OSX_FINDERSYNC_BROKER_BUNDLE_ID
            "${DEVELOPMENT_TEAM}.${APPLICATION_REV_DOMAIN}.${OSX_FINDERSYNC_BROKER_TARGET}")

        configure_file(FinderSyncBroker.entitlements.cmake ${CMAKE_CURRENT_BINARY_DIR}/FinderSyncBroker.entitlements)

        install_shell_integration_bundle(${OSX_PLUGINS_BINARY_DIR}/${OSX_FINDERSYNC_BROKER_TARGET}.app/
            ${OWNCLOUD_OSX_BUNDLE}/Contents/Library/LoginItems/${OSX_FINDERSYNC_BROKER_BUNDLE_ID}.app)

        if (BUILD_FILE_PROVIDER_MODULE)
            configure_file(FileProviderExt.entitlements.cmake ${CMAKE_CURRENT_BINARY_DIR}/FileProviderExt.entitlements)
            configure_file(FileProviderUIExt.entitlements.cmake ${CMAKE_CURRENT_BINARY_DIR}/FileProviderUIExt.entitlements)

            install_shell_integration_bundle(${OSX_PLUGINS_BINARY_DIR}/FileProviderExt.appex
                ${OSX_PLUGINS_INSTALL_DIR}/FileProviderExt.appex)

            install(DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION}/PackageFrameworks/RealmSwift.framework
                DESTINATION ${OSX_PLUGINS_INSTALL_DIR}/FileProviderExt.appex/Contents/Frameworks
                USE_SOURCE_PERMISSIONS)

            install_shell_integration_bundle(${OSX_PLUGINS_BINARY_DIR}/FileProviderUIExt.appex
                ${OSX_PLUGINS_INSTALL_DIR}/FileProviderUIExt.appex)

            install(DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}/${XCODE_TARGET_CONFIGURATION}/PackageFrameworks/RealmSwift.framework
                DESTINATION ${OSX_PLUGINS_INSTALL_DIR}/FileProviderUIExt.appex/Contents/Frameworks
                USE_SOURCE_PERMISSIONS)

            # File provider badge icon asset for items marked as "Always keep downloaded"
            install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/KeepDownloaded.icns
                DESTINATION ${OWNCLOUD_OSX_BUNDLE}/Contents/Resources)
        endif()
    endif()
endif()

