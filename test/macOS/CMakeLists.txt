# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Pins the identifiers the FinderSync XPC rendezvous depends on. Reads no bundle and starts
# no GUI, so it runs in PR CI — unlike the signed-bundle checks, which need a signing identity
# and a login session and therefore belong to the release pipeline.
nextcloud_add_test(FinderSyncBrokerIdentity)
nextcloud_add_test(FinderSyncPathNormalization)
nextcloud_add_test(SystraySyncControlMacOS)
nextcloud_add_test(MacSandboxUtility)

if(TARGET nextcloud AND BUILD_OWNCLOUD_OSX_BUNDLE)
    add_test(NAME SparklePublicKeyTest
        COMMAND ${CMAKE_COMMAND}
            "-DINFO_PLIST=$<TARGET_BUNDLE_CONTENT_DIR:nextcloud>/Info.plist"
            "-DEXPECTED_PUBLIC_KEY=${APPLICATION_SPARKLE_PUBLIC_ED_KEY}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/checksparklepublickey.cmake"
    )
endif()

if(BUILD_FILE_PROVIDER_MODULE)
    nextcloud_add_test(FileProviderXPCUtils)
    set_source_files_properties(testfileproviderxpcutils.cpp PROPERTIES COMPILE_FLAGS "-x objective-c++")
endif()
