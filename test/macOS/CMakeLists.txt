# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# Pins the identifiers the FinderSync XPC rendezvous depends on. Reads no bundle and starts
# no GUI, so it runs in PR CI — unlike the signed-bundle checks, which need a signing identity
# and a login session and therefore belong to the release pipeline.
nextcloud_add_test(FinderSyncBrokerIdentity)
nextcloud_add_test(FinderSyncPathNormalization)
nextcloud_add_test(MacUserNotificationPresentation)
nextcloud_add_test(MacUserNotificationImage)
nextcloud_add_test(SystraySyncControlMacOS)
nextcloud_add_test(MacSandboxUtility)
# This test compares the login home directory with Qt's home path.
set_property(TARGET MacSandboxUtilityTest PROPERTY TEST_LAUNCHER "")

nextcloud_add_test(CocoaInitializerMacOS)
nextcloud_add_test(MacQuitRequest)
nextcloud_add_test(FinderSyncServiceBranding)
nextcloud_add_test(LocalNetworkPermissionMacOS)
target_sources(LocalNetworkPermissionMacOSTest PRIVATE localnetworkpermissiontestconnection.mm)

if(TARGET nextcloud AND BUILD_OWNCLOUD_OSX_BUNDLE)
    foreach(client IN ITEMS nextcloud nextcloudcmd)
        if(TARGET ${client})
            add_test(
                NAME ${client}BundledSyncLibrariesTest
                COMMAND
                    ${CMAKE_TEST_LAUNCHER}
                    "${CMAKE_COMMAND}"
                    "-DCLIENT=$<TARGET_FILE_DIR:nextcloud>/$<TARGET_FILE_NAME:${client}>"
                    "-DFRAMEWORKS=$<TARGET_BUNDLE_CONTENT_DIR:nextcloud>/Frameworks"
                    "-DSYNC_LIBRARY=$<TARGET_SONAME_FILE_NAME:nextcloudsync>"
                    "-DCSYNC_LIBRARY=$<TARGET_SONAME_FILE_NAME:nextcloud_csync>"
                    -P
                    "${CMAKE_CURRENT_SOURCE_DIR}/checkbundledsynclibraries.cmake"
            )
        endif()
    endforeach()

    add_test(NAME CommandLineClientInBundleTest
        COMMAND ${CMAKE_COMMAND}
            "-DAPP_EXECUTABLE=$<TARGET_FILE:nextcloud>"
            "-DCOMMAND_LINE_CLIENT=$<TARGET_FILE_DIR:nextcloud>/${APPLICATION_EXECUTABLE}cmd"
            "-DEXPECT_COMMAND_LINE_CLIENT=${BUILD_COMMAND_LINE_CLIENT}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/checkcommandlineclient.cmake"
    )

    add_test(NAME SparkleInfoPlistKeysTest
        COMMAND ${CMAKE_COMMAND}
            "-DINFO_PLIST=$<TARGET_BUNDLE_CONTENT_DIR:nextcloud>/Info.plist"
            "-DEXPECT_SPARKLE_KEYS=${BUILD_UPDATER}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/checksparklekeys.cmake"
    )

    if(BUILD_UPDATER)
        add_test(NAME SparklePublicKeyTest
            COMMAND ${CMAKE_COMMAND}
                "-DINFO_PLIST=$<TARGET_BUNDLE_CONTENT_DIR:nextcloud>/Info.plist"
                "-DEXPECTED_PUBLIC_KEY=${APPLICATION_SPARKLE_PUBLIC_ED_KEY}"
                -P "${CMAKE_CURRENT_SOURCE_DIR}/checksparklepublickey.cmake"
        )
    endif()
endif()

if(SPARKLE_FOUND AND BUILD_UPDATER)
    nextcloud_add_test(SparkleUpdaterMacOS)
    target_sources(SparkleUpdaterMacOSTest PRIVATE sparkleupdatertestcontroller.mm)
    target_link_libraries(SparkleUpdaterMacOSTest PRIVATE ${SPARKLE_LIBRARY})
endif()

set_source_files_properties(
    testcocoainitializermacos.cpp
    testmacquitrequest.cpp
    testfindersyncservicebranding.cpp
    testlocalnetworkpermissionmacos.cpp
    testsparkleupdatermacos.cpp
    testxpcservicelifecycle.cpp
    PROPERTIES COMPILE_FLAGS "-x objective-c++ -fobjc-arc")
set_property(SOURCE
    localnetworkpermissiontestconnection.mm
    sparkleupdatertestcontroller.mm
    xpcservicetestpeer.mm
    APPEND PROPERTY COMPILE_OPTIONS -fobjc-arc)

set(native_tests
    MacUtility
    MacAppIcon
    MacDockIcon
    MacSandboxSecurityScopedAccess
    MacSandboxPersistentAccess
    MacTrayPopupImageUtils
    MacTrayPopupViewUtils
    MacTrayHoverView
    MacTrayAccountRow
    MacTrayRows
    MacNotificationCenter
)
if(BUILD_FILE_PROVIDER_MODULE)
    list(APPEND native_tests MacProgressObserver)
endif()

set(native_test_sources
    macutilitymock.mm
    securityscopedaccessmock.mm
    ncaccountrowdelegatemock.mm
    traypopupviewtestutils.mm
)
foreach(native_test IN LISTS native_tests)
    nextcloud_add_test(${native_test})
    string(TOLOWER "${native_test}" native_test_lowercase)
    set(native_test_source "test${native_test_lowercase}.cpp")
    set_source_files_properties(${native_test_source} PROPERTIES COMPILE_FLAGS "-x objective-c++")
    list(APPEND native_test_sources ${native_test_source})
endforeach()
set_property(SOURCE ${native_test_sources} APPEND PROPERTY COMPILE_OPTIONS -fobjc-arc)

# Isolate test requests from the desktop client's Notification Center entries.
set_target_properties(MacNotificationCenterTest PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_ROOT}/Modules/MacOSXBundleInfo.plist.in"
    MACOSX_BUNDLE_GUI_IDENTIFIER "com.nextcloud.desktopclient.tests.notificationcenter")

target_sources(MacUtilityTest PRIVATE macutilitymock.h macutilitymock.mm)
foreach(native_test IN ITEMS MacSandboxSecurityScopedAccess MacSandboxPersistentAccess)
    target_sources(${native_test}Test PRIVATE securityscopedaccessmock.h securityscopedaccessmock.mm)
endforeach()
foreach(native_test IN ITEMS MacTrayPopupViewUtils MacTrayHoverView MacTrayAccountRow MacTrayRows)
    target_sources(${native_test}Test PRIVATE traypopupviewtestutils.h traypopupviewtestutils.mm)
endforeach()
target_sources(MacTrayAccountRowTest PRIVATE ncaccountrowdelegatemock.h ncaccountrowdelegatemock.mm)

if(BUILD_FILE_PROVIDER_MODULE)
    nextcloud_add_test(XPCServiceLifecycle)
    target_sources(XPCServiceLifecycleTest PRIVATE xpcservicetestpeer.mm)
    nextcloud_add_test(FileProviderXPCUtils)
    target_sources(FileProviderXPCUtilsTest PRIVATE testfileprovideritem.mm)
    # Keep NSUserDefaults writes out of the application's preferences domain.
    set_target_properties(FileProviderXPCUtilsTest PROPERTIES
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_ROOT}/Modules/MacOSXBundleInfo.plist.in"
        MACOSX_BUNDLE_GUI_IDENTIFIER "com.nextcloud.desktopclient.tests.fileproviderxpcutils")
    set_source_files_properties(testfileproviderxpcutils.cpp PROPERTIES COMPILE_FLAGS "-x objective-c++ -fobjc-arc")
    set_property(SOURCE testfileprovideritem.mm APPEND PROPERTY COMPILE_OPTIONS -fobjc-arc)
endif()
