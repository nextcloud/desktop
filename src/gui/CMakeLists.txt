# SPDX-FileCopyrightText: 2017 Nextcloud GmbH and Nextcloud contributors
# SPDX-FileCopyrightText: 2014 ownCloud GmbH
# SPDX-License-Identifier: GPL-2.0-or-later
project(gui)
include(CheckQmlWindowCloseShortcuts)

find_package(Qt${QT_MAJOR_VERSION} REQUIRED COMPONENTS Widgets Svg Qml Quick QuickControls2 QuickWidgets Xml Network)
find_package(KF6Archive REQUIRED)
find_package(KF6GuiAddons)

if(CMAKE_BUILD_TYPE MATCHES Debug)
    add_definitions(-DQT_QML_DEBUG)
endif()

IF(BUILD_UPDATER)
    add_subdirectory(updater)
endif()

# Icon switch: if branding is done, use the neutral state icons
set(STATE_SUBDIR "")
if(APPLICATION_NAME STREQUAL "Nextcloud" OR APPLICATION_NAME STREQUAL "NextcloudDev")
    set(STATE_SUBDIR "nextcloud/")
endif()

# Embed the call-notification ringtone only on platforms that actually play
# it. macOS (AVAudioPlayer) and Windows (XAudio2) read the WAV from the
# extracted QRC cache. The Linux libcanberra backend plays the XDG
# "phone-incoming-call" sound-theme event by id and never reads this file,
# so embedding it on Linux just bloats the binary by ~900 KB.
if(APPLE OR WIN32)
    set(CALL_NOTIFICATION_WAV_FILE_ENTRY "<file>theme/call-notification.wav</file>")
else()
    set(CALL_NOTIFICATION_WAV_FILE_ENTRY "")
endif()
configure_file(${CMAKE_SOURCE_DIR}/theme.qrc.in ${CMAKE_SOURCE_DIR}/theme.qrc)
set(theme_dir ${CMAKE_SOURCE_DIR}/theme)

set(client_UI_SRCS
    advancedsettings.ui
    accountsettings.ui
    conflictdialog.ui
    invalidfilenamedialog.ui
    caseclashfilenamedialog.ui
    foldercreationdialog.ui
    folderwizardsourcepage.ui
    folderwizardtargetpage.ui
    generalsettings.ui
    infosettings.ui
    legalnotice.ui
    ignorelisteditor.ui
    ignorelisttablewidget.ui
    networksettings.ui
    sslerrordialog.ui
    passwordinputdialog.ui
    proxyauthdialog.ui
    mnemonicdialog.ui
    vfsdownloaderrordialog.ui
)

qt_add_resources(client_UI_SRCS ../../resources.qrc ${CMAKE_SOURCE_DIR}/theme.qrc)

set(client_SRCS
    accountmanager.h
    accountmanager.cpp
    advancedsettings.h
    advancedsettings.cpp
    accountsettings.h
    accountsettings.cpp
    accountsetupfromcommandlinejob.h
    accountsetupfromcommandlinejob.cpp
    accountsetupcommandlinemanager.h
    accountsetupcommandlinemanager.cpp
    application.h
    application.cpp
    invalidfilenamedialog.h
    invalidfilenamedialog.cpp
    caseclashfilenamedialog.h
    caseclashfilenamedialog.cpp
    callstatechecker.h
    callstatechecker.cpp
    notificationsoundplayer.h
    notificationsoundplayer.cpp
    notificationsoundplayer_p.h
    conflictdialog.h
    conflictdialog.cpp
    conflictsolver.h
    conflictsolver.cpp
    connectionvalidator.h
    connectionvalidator.cpp
    localnetworkpermission.h
    editlocallyjob.h
    editlocallyjob.cpp
    editlocallymanager.h
    editlocallymanager.cpp
    editlocallyverificationjob.h
    editlocallyverificationjob.cpp
    filetagmodel.h
    filetagmodel.cpp
    folder.h
    folder.cpp
    foldercreationdialog.h
    foldercreationdialog.cpp
    folderman.h
    folderman.cpp
    folderstatusmodel.h
    folderstatusmodel.cpp
    folderstatusdelegate.h
    folderstatusdelegate.cpp
    folderstatusview.h
    folderstatusview.cpp
    folderwatcher.h
    folderwatcher.cpp
    folderwizard.h
    folderwizard.cpp
    generalsettings.h
    generalsettings.cpp
    infosettings.h
    infosettings.cpp
    legalnotice.h
    legalnotice.cpp
    ignorelisteditor.h
    ignorelisteditor.cpp
    ignorelisttablewidget.h
    ignorelisttablewidget.cpp
    lockwatcher.h
    lockwatcher.cpp
    networkinformation.h
    networkinformation.cpp
    networksettings.h
    networksettings.cpp
    ocsnavigationappsjob.h
    ocsnavigationappsjob.cpp
    ocsjob.h
    ocsjob.cpp
    ocssharejob.h
    ocssharejob.cpp
    ocsshareejob.h
    ocsshareejob.cpp
    openfilemanager.h
    openfilemanager.cpp
    owncloudgui.h
    owncloudgui.cpp
    owncloudsetupwizard.h
    owncloudsetupwizard.cpp
    passwordinputdialog.h
    passwordinputdialog.cpp
    selectivesyncdialog.h
    selectivesyncdialog.cpp
    settingsdialog.h
    settingsdialog.cpp
    settingspanelstyle.h
    settingspanelstyle.cpp
    settingsswitch.h
    settingsswitch.cpp
    sharemanager.h
    sharemanager.cpp
    profilepagewidget.h
    profilepagewidget.cpp
    sharee.h
    sharee.cpp
    sslbutton.h
    sslbutton.cpp
    sslerrordialog.h
    sslerrordialog.cpp
    syncrunfilelog.h
    syncrunfilelog.cpp
    systray.h
    systray.cpp
    userinfo.h
    userinfo.cpp
    vfsdownloaderrordialog.h
    vfsdownloaderrordialog.cpp
    windowshortcutfilter.h
    windowshortcutfilter.cpp
    accountstate.h
    accountstate.cpp
    authenticationdialog.h
    authenticationdialog.cpp
    proxyauthhandler.h
    proxyauthhandler.cpp
    proxyauthdialog.h
    proxyauthdialog.cpp
    tooltipupdater.h
    tooltipupdater.cpp
    urischemehandler.h
    urischemehandler.cpp
    notificationconfirmjob.h
    notificationconfirmjob.cpp
    guiutility.h
    guiutility.cpp
    elidedlabel.h
    elidedlabel.cpp
    iconutils.h
    iconutils.cpp
    remotewipe.h
    remotewipe.cpp
    userstatusselectormodel.h
    userstatusselectormodel.cpp
    emojimodel.h
    emojimodel.cpp
    syncconflictsmodel.h
    syncconflictsmodel.cpp
    fileactivitylistmodel.h
    fileactivitylistmodel.cpp
    filedetails/datefieldbackend.h
    filedetails/datefieldbackend.cpp
    filedetails/filedetails.h
    filedetails/filedetails.cpp
    filedetails/sharemodel.h
    filedetails/sharemodel.cpp
    filedetails/shareemodel.h
    filedetails/shareemodel.cpp
    filedetails/sortedsharemodel.h
    filedetails/sortedsharemodel.cpp
    governance/governancenetworkjob.h
    governance/governancenetworkjob.cpp
    governance/getgovernancelabels.h
    governance/getgovernancelabels.cpp
    governance/getavailablegovernancelabels.h
    governance/getavailablegovernancelabels.cpp
    governance/applygovernancelabel.h
    governance/applygovernancelabel.cpp
    governance/deletegovernancelabel.h
    governance/deletegovernancelabel.cpp
    governance/typedgovernancenetworkjob.h
    governance/typedgovernancenetworkjob.cpp
    governance/ocsgovernancejob.h
    governance/ocsgovernancejob.cpp
    governance/typedwithlabelidgovernancenetworkjob.h
    governance/typedwithlabelidgovernancenetworkjob.cpp
    governance/governancelabelinfo.h
    governance/governancelabelinfo.cpp
    governance/governancelabelslistmodel.h
    governance/governancelabelslistmodel.cpp
    governance/governancetypes.h
    tray/svgimageprovider.h
    tray/svgimageprovider.cpp
    activity/syncstatussummary.h
    activity/syncstatussummary.cpp
    activity/activitydata.h
    activity/activitydata.cpp
    activity/activitylistmodel.h
    activity/activitylistmodel.cpp
    activity/folderreportingstate.h
    activity/syncconflicttracker.cpp
    activity/syncconflicttracker.h
    tray/asyncimageresponse.cpp
    tray/trayimageprovider.cpp
    tray/trayaccountmenupolicy.h
    tray/trayactivationpolicy.h
    tray/trayaccountappsmodel.h
    tray/trayaccountappsmodel.cpp
    tray/usermodel.h
    tray/usermodel.cpp
    activity/notificationhandler.h
    activity/notificationhandler.cpp
    activity/sortedactivitylistmodel.h
    activity/sortedactivitylistmodel.cpp
    creds/credentialsfactory.h
    activity/talkreply.cpp
    creds/credentialsfactory.cpp
    creds/httpcredentialsgui.h
    creds/httpcredentialsgui.cpp
    creds/flow2auth.h
    creds/flow2auth.cpp
    creds/webflowcredentials.h
    creds/webflowcredentials.cpp
    wizard/accountwizardcontroller.h
    wizard/accountwizardcontroller.cpp
    wizard/browserreauthcontroller.h
    wizard/browserreauthcontroller.cpp
    wizard/browserreauthwindow.h
    wizard/browserreauthwindow.cpp
    integration/fileactionsmodel.h
    integration/fileactionsmodel.cpp
    )

if (NOT DISABLE_ACCOUNT_MIGRATION)
    list(APPEND client_SRCS
        legacyaccountselectiondialog.h
        legacyaccountselectiondialog.cpp
    )
endif()

IF(BUILD_UPDATER)
    set(updater_SRCS
        updater/installersignature.h
        updater/installersignature.cpp
        updater/ocupdater.h
        updater/ocupdater.cpp
        updater/updateinfo.h
        updater/updateinfo.cpp
        updater/updater.h
        updater/updater.cpp
    )

    if(WIN32)
        list(APPEND updater_SRCS updater/installersignature_win.cpp)
        list(APPEND updater_DEPS wintrust crypt32)
    endif()
endif()

add_subdirectory(search)
add_subdirectory(sharing)
include(assistant/CMakeLists.txt)
list(APPEND client_SRCS ${assistant_SRCS})
qt_add_resources(client_UI_SRCS ${assistant_QRC})

IF( APPLE )
    list(APPEND client_SRCS
        cocoainitializer_mac.mm
        systray_mac_common.mm
        notificationsoundplayer_mac.mm
        macOS/singleinstancemanager_mac.mm
        systray_mac_usernotifications.mm
        macOS/usernotificationrequest.mm
        macOS/usernotificationimage_mac.mm
        macOS/usernotificationrequest.h
        macOS/usernotificationpresentation.h
        macOS/usernotificationpresentation.cpp
        macOS/pendingattachment.h
        macOS/pendingattachment.cpp
        macOS/usernotificationimage.h
        macOS/usernotificationimage.cpp
        macOS/localnetworkpermission.mm
        macOS/lowpowergpu_mac.h
        macOS/lowpowergpu_mac.mm
        macOS/quitrequest_mac.h
        macOS/quitrequest_mac.mm
        macOS/macsandboxfilepicker.h
        macOS/macsandboxfilepicker.mm
        macOS/macsandboxfolderpicker.h
        macOS/macsandboxfolderpicker.mm
        macOS/macsandboxpanelutils.h
        macOS/macsandboxpanelutils.mm
        # macOS tray account popup: one type per header/implementation pair.
        # Shared foundation first, then the base hover view, rows, popups and the
        # public entry point (OCC::showMacOSTrayPopup / hideMacOSTrayPopup).
        macOS/trayaccountpopup/trayaccountpopupgeometry.h
        macOS/trayaccountpopup/trayaccountpopupmetrics.h
        macOS/trayaccountpopup/trayaccountpopuppresentation.h
        macOS/trayaccountpopup/trayaccountpopupimageutils.h
        macOS/trayaccountpopup/trayaccountpopupimageutils.mm
        macOS/trayaccountpopup/trayaccountpopupviewutils.h
        macOS/trayaccountpopup/trayaccountpopupviewutils.mm
        macOS/trayaccountpopup/nchoverview.h
        macOS/trayaccountpopup/nchoverview.mm
        macOS/trayaccountpopup/nchighlightview.h
        macOS/trayaccountpopup/nchighlightview.mm
        macOS/trayaccountpopup/ncaccountrow.h
        macOS/trayaccountpopup/ncaccountrow.mm
        macOS/trayaccountpopup/ncactionrow.h
        macOS/trayaccountpopup/ncactionrow.mm
        macOS/trayaccountpopup/ncsectionheaderrow.h
        macOS/trayaccountpopup/ncsectionheaderrow.mm
        macOS/trayaccountpopup/ncstaticinforow.h
        macOS/trayaccountpopup/ncstaticinforow.mm
        macOS/trayaccountpopup/ncpointinghandbutton.h
        macOS/trayaccountpopup/ncpointinghandbutton.mm
        macOS/trayaccountpopup/ncalertboxrow.h
        macOS/trayaccountpopup/ncalertboxrow.mm
        macOS/trayaccountpopup/ncspacerview.h
        macOS/trayaccountpopup/ncspacerview.mm
        macOS/trayaccountpopup/ncappspopup.h
        macOS/trayaccountpopup/ncappspopup.mm
        macOS/trayaccountpopup/ncnotificationactionspopup.h
        macOS/trayaccountpopup/ncnotificationactionspopup.mm
        macOS/trayaccountpopup/ncaccountactionspopup.h
        macOS/trayaccountpopup/ncaccountactionspopup.mm
        macOS/trayaccountpopup/nctraypopup.h
        macOS/trayaccountpopup/nctraypopup.mm
        macOS/trayaccountpopup/trayaccountpopup_mac.mm
        # FinderSync XPC is independent of File Provider — always built on macOS
        ../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncProtocol.h
        ../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncAppProtocol.h
        ../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncBrokerProtocol.h
        ../../shell_integration/MacOSX/NextcloudIntegration/FinderSyncExt/Services/FinderSyncBrokerClientProtocol.h
        macOS/findersyncbrokeridentity.h
        macOS/findersyncbrokeridentity.cpp
        macOS/findersyncbrokerregistrar.h
        macOS/findersyncbrokerregistrar_mac.mm
        macOS/findersyncxpc.h
        macOS/findersyncxpc_mac.mm
        macOS/findersyncservice.h
        macOS/findersyncservice.mm
        foregroundbackground_interface.h
        foregroundbackground_mac.mm
        foregroundbackground_cocoa.mm
        nativetitlebar_mac.h
        nativetitlebar_mac.mm
        folderwatcher_mac.cpp)
    set_property(SOURCE
        cocoainitializer_mac.mm
        macOS/localnetworkpermission.mm
        macOS/findersyncxpc_mac.mm
        macOS/findersyncservice.mm
        macOS/fileproviderservice.mm
        updater/sparkleupdater_mac.mm
        macOS/trayaccountpopup/trayaccountpopupimageutils.mm
        macOS/trayaccountpopup/trayaccountpopupviewutils.mm
        macOS/trayaccountpopup/nchoverview.mm
        macOS/trayaccountpopup/nchighlightview.mm
        macOS/trayaccountpopup/ncaccountrow.mm
        macOS/trayaccountpopup/ncstaticinforow.mm
        macOS/trayaccountpopup/ncsectionheaderrow.mm
        systray_mac_common.mm
        notificationsoundplayer_mac.mm
        macOS/lowpowergpu_mac.mm
        macOS/quitrequest_mac.mm
        macOS/macsandboxfilepicker.mm
        macOS/macsandboxfolderpicker.mm
        macOS/macsandboxpanelutils.mm
        macOS/trayaccountpopup/ncactionrow.mm
        macOS/trayaccountpopup/ncpointinghandbutton.mm
        macOS/trayaccountpopup/ncalertboxrow.mm
        macOS/trayaccountpopup/ncspacerview.mm
        macOS/trayaccountpopup/ncappspopup.mm
        macOS/trayaccountpopup/ncnotificationactionspopup.mm
        macOS/trayaccountpopup/ncaccountactionspopup.mm
        macOS/trayaccountpopup/nctraypopup.mm
        macOS/trayaccountpopup/trayaccountpopup_mac.mm
        macOS/singleinstancemanager_mac.mm
        systray_mac_usernotifications.mm
        macOS/usernotificationrequest.mm
        macOS/usernotificationimage_mac.mm
        macOS/findersyncbrokerregistrar_mac.mm
        macOS/fileprovider_mac.mm
        macOS/fileproviderdomainmanager.mm
        macOS/fileprovidereditlocallyjob_mac.mm
        macOS/fileprovideritemmetadata_mac.mm
        macOS/fileprovidersettingscontroller_mac.mm
        macOS/fileproviderutils_mac.mm
        macOS/fileproviderxpc_mac.mm
        macOS/fileproviderxpc_mac_utils.mm
        macOS/progressobserver.m
        foregroundbackground_mac.mm
        foregroundbackground_cocoa.mm
        nativetitlebar_mac.mm
        socketapi/socketapi_mac.mm
        APPEND PROPERTY COMPILE_OPTIONS -fobjc-arc
    )
    if (BUILD_FILE_PROVIDER_MODULE)
        list(APPEND client_SRCS
            # XPC Protocol files from shell_integration/MacOSX/NextcloudIntegration/
            ../../shell_integration/MacOSX/NextcloudFileProviderKit/Sources/NextcloudFileProviderXPC/include/NextcloudFileProviderXPC.h
            # End of XPC protocol files
            macOS/fileprovider.h
            macOS/fileprovider_mac.mm
            macOS/fileproviderdomainmanager.h
            macOS/fileproviderdomainmanager.mm
            macOS/fileprovidereditlocallyjob.h
            macOS/fileprovidereditlocallyjob.cpp
            macOS/fileprovidereditlocallyjob_mac.mm
            macOS/fileprovideritemmetadata.h
            macOS/fileprovideritemmetadata.cpp
            macOS/fileprovideritemmetadata_mac.mm
            macOS/fileproviderservice.h
            macOS/fileproviderservice.mm
            macOS/fileprovidersettingscontroller.h
            macOS/fileprovidersettingscontroller_mac.mm
            macOS/fileproviderutils.h
            macOS/fileproviderutils_mac.h
            macOS/fileproviderutils_mac.mm
            macOS/fileproviderxpc.h
            macOS/fileproviderxpcconnection.h
            macOS/fileproviderxpc_mac.mm
            macOS/fileproviderxpc_mac_utils.h
            macOS/fileproviderxpc_mac_utils.mm
            macOS/progressobserver.h
            macOS/progressobserver.m)
    endif()

    if(SPARKLE_FOUND AND BUILD_UPDATER)
        # Define this, we need to check in updater.cpp
        add_definitions(-DHAVE_SPARKLE)
        list(APPEND updater_SRCS updater/sparkleupdater_mac.mm updater/sparkleupdater.h)
        list(APPEND updater_DEPS ${SPARKLE_LIBRARY})

        # Sparkle.framework is installed from here because macdeployqt's CopyFramework breaks on this bundle
        # as its logic is tightly tailored around Qt frameworks
        install(DIRECTORY "${SPARKLE_LIBRARY}"
                DESTINATION "${OWNCLOUD_OSX_BUNDLE}/Contents/Frameworks" USE_SOURCE_PERMISSIONS)

    endif()
ENDIF()
IF( NOT APPLE )
    list(APPEND client_SRCS trayaccountpopup_qt.cpp localnetworkpermission.cpp)
ENDIF()

IF( NOT WIN32 AND NOT APPLE )
    set(client_SRCS ${client_SRCS} folderwatcher_linux.cpp notificationsoundplayer_linux.cpp)
ENDIF()
IF( WIN32 )
    set(client_SRCS
        ${client_SRCS}
        folderwatcher_win.cpp
        notificationsoundplayer_win.cpp
        navigationpaneentrypolicy.h
        navigationpanehelper.h
        navigationpanehelper.cpp
        shellextensionsserver.cpp
        ${CMAKE_SOURCE_DIR}/src/common/shellextensionutils.cpp)
ENDIF()

find_package(Qt${QT_VERSION_MAJOR} ${REQUIRED_QT_VERSION} COMPONENTS LinguistTools)
if(Qt${QT_MAJOR_VERSION}LinguistTools_FOUND)
    qt_add_translation(client_I18N ${TRANSLATIONS})
endif()

IF( WIN32 )
    set(NC_VERSION_FILETYPE VFT_APP)
    configure_file(
      ${CMAKE_CURRENT_SOURCE_DIR}/version.rc.in
      ${CMAKE_CURRENT_BINARY_DIR}/version.rc
      @ONLY)
    set(client_version ${CMAKE_CURRENT_BINARY_DIR}/version.rc)
    IF(NOT MSVC)
        set(client_manifest ${CMAKE_CURRENT_SOURCE_DIR}/manifest-mingw.rc)
    ENDIF()
ENDIF()

set( final_src
    ${client_SRCS}
    ${client_UI_SRCS}
    ${guiMoc}
    ${client_I18N}
    ${3rdparty_MOC}
)

if(Qt${QT_MAJOR_VERSION}Keychain_FOUND)
    list(APPEND libsync_LINK_TARGETS Qt6::keychain)
endif()

# add executable icon on windows and osx
include(GenerateIconsUtils)

# For historical reasons we can not use the application_shortname
# for ownCloud but must rather set it manually.
if (NOT DEFINED APPLICATION_ICON_NAME)
    set(APPLICATION_ICON_NAME ${APPLICATION_SHORTNAME})
endif()

if(NOT DEFINED APPLICATION_FOLDER_ICON_INDEX)
    set(APPLICATION_FOLDER_ICON_INDEX 0)
endif()

add_subdirectory("${CMAKE_SOURCE_DIR}/cmake/svgtopng" svgtopng)
ecm_mark_nongui_executable(svgtopng)

set(STATE_ICONS_COLORS colored black white)
set(STATE_ICONS_NAMES state-error state-ok state-pause state-sync state-offline state-warning)
set(STATE_ICONS_PNG)

# The build renders the state icons into the build directory and embeds them under the names the client looks up.
foreach(state_icons_color ${STATE_ICONS_COLORS})
    foreach(state_icon_name ${STATE_ICONS_NAMES})
        foreach(size IN ITEMS 16;32;64;128;256)
            set(state_icon_png "${state_icons_color}/${state_icon_name}-${size}.png")
            add_png_from_svg("${theme_dir}/${state_icons_color}/${STATE_SUBDIR}${state_icon_name}.svg" ${size} "${CMAKE_CURRENT_BINARY_DIR}/theme/${state_icon_png}")
            set_source_files_properties("${CMAKE_CURRENT_BINARY_DIR}/theme/${state_icon_png}" PROPERTIES QT_RESOURCE_ALIAS "theme/${state_icon_png}")
            list(APPEND STATE_ICONS_PNG "${CMAKE_CURRENT_BINARY_DIR}/theme/${state_icon_png}")
        endforeach()
    endforeach()
endforeach()

if ((APPLICATION_ICON_SET MATCHES "PNG")
    AND
    (NOT EXISTS "${theme_dir}/colored/${APPLICATION_ICON_NAME}-icon.svg"))
  # We may have no svg application icon in when customers use PNG
  # icons in brander, but theme.qrc expects a svg icon.
  file(TOUCH "${theme_dir}/colored/${APPLICATION_ICON_NAME}-icon.svg")
endif()

set(APP_ICONS_DIR "${CMAKE_CURRENT_BINARY_DIR}/theme/colored")

if(WIN32)
  set(STARTMENU_ICON_SVG "${theme_dir}/colored/${APPLICATION_ICON_NAME}-w10startmenu.svg")
  set(STARTMENU_ICONS)
  foreach(size IN ITEMS 70;150)
    add_png_from_svg("${STARTMENU_ICON_SVG}" ${size} "${APP_ICONS_DIR}/${size}-${APPLICATION_ICON_NAME}-w10startmenu.png")
    list(APPEND STARTMENU_ICONS "${APP_ICONS_DIR}/${size}-${APPLICATION_ICON_NAME}-w10startmenu.png")
  endforeach()
  add_custom_target(startmenu_icons ALL DEPENDS ${STARTMENU_ICONS})
endif()

set(APP_ICON_SVG "${theme_dir}/colored/${APPLICATION_ICON_NAME}-icon.svg")

# generate secondary icon if available (currently for Windows only)--------------------------------------
set(APP_SECONDARY_ICONS "${theme_dir}/colored/icons")
set(APP_ICON_WIN_FOLDER_SVG "${APP_SECONDARY_ICONS}/${APPLICATION_ICON_NAME}-icon-win-folder.svg")

# generate primary icon from SVG --------------------------------------
set(APP_ICON_SIZES 16;24;32;48;64;128;256;512;1024)

set(OWNCLOUD_ICONS)

foreach(size IN LISTS APP_ICON_SIZES)
    set(app_icon_png "${APP_ICONS_DIR}/${size}-${APPLICATION_ICON_NAME}-icon.png")
    add_png_from_svg("${APP_ICON_SVG}" ${size} "${app_icon_png}")
    set_source_files_properties("${app_icon_png}" PROPERTIES QT_RESOURCE_ALIAS "theme/colored/${APPLICATION_ICON_NAME}-icon-${size}.png")
    list(APPEND OWNCLOUD_ICONS "${app_icon_png}")
endforeach()

if(APPLE AND MACOS_USE_ICON_COMPOSER)
    include(CompileAppleIconComposer)
    compile_apple_icon_composer(
        "${CMAKE_SOURCE_DIR}/theme/colored/AppIcon.icon"
        "${CMAKE_CURRENT_BINARY_DIR}/AppIconCompiled"
        APP_ICON
        # Adds the file provider extension's logo symbol for MACOSX_BUNDLE_SYMBOL_NAME.
        "${CMAKE_SOURCE_DIR}/shell_integration/MacOSX/NextcloudIntegration/FileProviderExt/Assets.xcassets")
else()
    ecm_add_app_icon(APP_ICON ICONS "${OWNCLOUD_ICONS}" OUTFILE_BASENAME "${APPLICATION_ICON_NAME}")
endif()

if(WIN32 AND EXISTS ${APP_ICON_WIN_FOLDER_SVG})
    get_filename_component(output_icon_name_win ${APP_ICON_WIN_FOLDER_SVG} NAME_WLE)
    set(OWNCLOUD_ICONS_WIN_FOLDER)

    # Product icon (for smallest size)
    foreach(size IN ITEMS 16;20)
        add_png_from_svg("${APP_ICON_SVG}" ${size} "${APP_ICONS_DIR}/icons/${size}-${output_icon_name_win}.png" "${APP_SECONDARY_ICONS}")
        list(APPEND OWNCLOUD_ICONS_WIN_FOLDER "${APP_ICONS_DIR}/icons/${size}-${output_icon_name_win}.png")
    endforeach()

    # Product icon with Windows folder (for sizes larger than 20)
    foreach(size IN ITEMS 24;32;40;48;64;128;256;512;1024)
        add_png_from_svg("${APP_ICON_WIN_FOLDER_SVG}" ${size} "${APP_ICONS_DIR}/icons/${size}-${output_icon_name_win}.png")
        list(APPEND OWNCLOUD_ICONS_WIN_FOLDER "${APP_ICONS_DIR}/icons/${size}-${output_icon_name_win}.png")
    endforeach()

    set(APP_ICON_WIN_FOLDER_ICO_NAME "${APPLICATION_ICON_NAME}-win-folder")
    ecm_add_app_icon(APP_ICON ICONS ${OWNCLOUD_ICONS_WIN_FOLDER} OUTFILE_BASENAME "${APP_ICON_WIN_FOLDER_ICO_NAME}")

    # We need to patch the resource files generated by `ecm_add_app_icon` to allow multiple icons in the same executable.
    file(WRITE  "${CMAKE_CURRENT_BINARY_DIR}/${APP_ICON_WIN_FOLDER_ICO_NAME}.rc.in" "\n") # avoid resource linker complaining about duplicate icon resources
    file(WRITE  "${CMAKE_CURRENT_BINARY_DIR}/${APPLICATION_ICON_NAME}.rc.in" "IDI_ICON1        ICON        DISCARDABLE    \"${CMAKE_CURRENT_BINARY_DIR}/${APPLICATION_ICON_NAME}.ico\"\n")
    file(APPEND "${CMAKE_CURRENT_BINARY_DIR}/${APPLICATION_ICON_NAME}.rc.in" "IDI_ICON2        ICON        DISCARDABLE    \"${CMAKE_CURRENT_BINARY_DIR}/${APP_ICON_WIN_FOLDER_ICO_NAME}.ico\"\n")

    # The icon index used in code is 0-indexed, whereas the resource starts indexing from 1.
    set(APPLICATION_FOLDER_ICON_INDEX 1)
endif()

# --------------------------------------

if(UNIX AND NOT APPLE)
  set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -fPIE")
  set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -fPIE")
  set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -pie")
endif()

if(CMAKE_SYSTEM_NAME STREQUAL "FreeBSD")
  set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -L/usr/local/lib")
endif()

add_library(nextcloudCore STATIC ${final_src})
qt_add_resources(nextcloudCore "generatedicons" PREFIX "/client" FILES ${STATE_ICONS_PNG} ${OWNCLOUD_ICONS})
add_qml_window_close_shortcut_check("${CMAKE_CURRENT_SOURCE_DIR}" nextcloudCore)

target_link_libraries(nextcloudCore
  PUBLIC
  Nextcloud::sync
  Qt::Widgets
  Qt::Svg
  Qt::Network
  Qt::Xml
  Qt::Qml
  Qt::Quick
  Qt::QuickControls2
  Qt::QuickWidgets
  KF6::Archive
  KDAB::kdsingleapplication
  )

if(KF6GuiAddons_FOUND)
  target_link_libraries(nextcloudCore
    PUBLIC
    KF6::GuiAddons
  )
  add_definitions(-DHAVE_KGUIADDONS)
endif()

target_compile_definitions(nextcloudCore PRIVATE -DQT_NO_KEYWORDS)

if(KF6DBusAddons_FOUND)
    target_link_libraries(nextcloudCore PUBLIC KF6::DBusAddons)
endif()

add_subdirectory(socketapi)

# skip unity inclusion for files which cause problems with a CMake unity build
set_property(SOURCE
    ${CMAKE_CURRENT_SOURCE_DIR}/socketapi/socketapi.cpp
    PROPERTY SKIP_UNITY_BUILD_INCLUSION ON)

foreach(FILE IN LISTS client_UI_SRCS)
	set_property(SOURCE ${FILE} PROPERTY SKIP_UNITY_BUILD_INCLUSION ON)
endforeach()

set_target_properties(nextcloudCore
  PROPERTIES
  AUTOUIC ON
  AUTOMOC ON
)

target_include_directories(nextcloudCore
  PUBLIC
  ${CMAKE_CURRENT_BINARY_DIR}
  ${CMAKE_CURRENT_SOURCE_DIR}
)

if(NOT BUILD_OWNCLOUD_OSX_BUNDLE)
    if(NOT WIN32)
        foreach(size IN LISTS APP_ICON_SIZES)
            install(FILES "${APP_ICONS_DIR}/${size}-${APPLICATION_ICON_NAME}-icon.png" RENAME ${APPLICATION_ICON_NAME}.png DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/${size}x${size}/apps)
        endforeach()

        # A brand may provide further sizes, such as 22 pixels.
        file(GLOB provided_app_icons "${theme_dir}/colored/*-${APPLICATION_ICON_NAME}-icon.png")
        foreach(provided_app_icon ${provided_app_icons})
            get_filename_component(provided_app_icon_name "${provided_app_icon}" NAME)
            string(REPLACE "-${APPLICATION_ICON_NAME}-icon.png" "" size "${provided_app_icon_name}")
            if(NOT size IN_LIST APP_ICON_SIZES)
                install(FILES "${provided_app_icon}" RENAME ${APPLICATION_ICON_NAME}.png DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/${size}x${size}/apps)
            endif()
        endforeach()
        install(FILES ${client_I18N} DESTINATION ${CMAKE_INSTALL_DATADIR}/${APPLICATION_EXECUTABLE}/i18n)
    else()
        install(FILES ${STARTMENU_ICONS} DESTINATION bin/visualelements)
        install(FILES "${theme_dir}/${APPLICATION_EXECUTABLE}.VisualElementsManifest.xml" DESTINATION bin)
        install(FILES ${client_I18N} DESTINATION i18n)
    endif()

    # we may not add MACOSX_BUNDLE here, if not building one
    add_executable(nextcloud WIN32 main.cpp ${client_version} ${client_manifest} ${APP_ICON})
    set_target_properties(nextcloud PROPERTIES
      OUTPUT_NAME "${APPLICATION_EXECUTABLE}"
    )
else()
    # set(CMAKE_INSTALL_PREFIX ".") # Examples use /Applications. hurmpf.
    if(MACOS_USE_ICON_COMPOSER)
        set(MACOSX_BUNDLE_ICON_FILE "AppIcon")
        # Modern Icon Composer path also publishes CFBundleIconName so Finder
        # finds the asset in the bundle's Assets.car.
        set(MACOSX_BUNDLE_ICON_NAME_BLOCK "<key>CFBundleIconName</key>\n    <string>AppIcon</string>")
        # Finder shows this symbol instead of the app icon for classic sync folders in its
        # sidebar, because the FinderSync extension is part of this app.
        set(MACOSX_BUNDLE_SYMBOL_NAME "FileProviderDomainSymbol")
    else()
        set(MACOSX_BUNDLE_ICON_FILE "${APPLICATION_ICON_NAME}.icns")
        set(MACOSX_BUNDLE_ICON_NAME_BLOCK "")
        # Without an asset catalog, only system symbols are available.
        set(MACOSX_BUNDLE_SYMBOL_NAME "cloud")
    endif()

    # Only Sparkle reads these keys.
    if(BUILD_UPDATER)
        set(MACOSX_BUNDLE_SPARKLE_BLOCK
            "<key>SUShowReleaseNotes</key>\n"
            "    <false/>\n"
            "    <key>SUPublicDSAKeyFile</key>\n"
            "    <string>dsa_pub.pem</string>\n"
            "    <key>SUPublicEDKey</key>\n"
            "    <string>${APPLICATION_SPARKLE_PUBLIC_ED_KEY}</string>\n"
            "    <key>SUEnableInstallerLauncherService</key>\n"
            "    <true/>")
        string(JOIN "" MACOSX_BUNDLE_SPARKLE_BLOCK ${MACOSX_BUNDLE_SPARKLE_BLOCK})
    else()
        set(MACOSX_BUNDLE_SPARKLE_BLOCK "")
    endif()

    # we must add MACOSX_BUNDLE only if building a bundle
    add_executable(nextcloud WIN32 MACOSX_BUNDLE main.cpp ${APP_ICON})

    if (BUILD_OWNCLOUD_OSX_BUNDLE)
      set_target_properties(nextcloud PROPERTIES
        OUTPUT_NAME "${APPLICATION_NAME}")
    else()
      set_target_properties(nextcloud PROPERTIES
        OUTPUT_NAME "${APPLICATION_EXECUTABLE}")
    endif()

    set (QM_DIR ${OWNCLOUD_OSX_BUNDLE}/Contents/Resources/Translations)
    install(FILES ${client_I18N} DESTINATION ${QM_DIR})
    get_target_property(_qmake Qt::qmake LOCATION)
    execute_process(COMMAND ${_qmake} -query QT_INSTALL_TRANSLATIONS
        OUTPUT_VARIABLE QT_TRANSLATIONS_DIR
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    file(GLOB qt_I18N ${QT_TRANSLATIONS_DIR}/qt_??.qm ${QT_TRANSLATIONS_DIR}/qt_??_??.qm)
    install(FILES ${qt_I18N} DESTINATION ${QM_DIR})
    file(GLOB qtbase_I18N ${QT_TRANSLATIONS_DIR}/qtbase_??.qm ${QT_TRANSLATIONS_DIR}/qt_??_??.qm)
    install(FILES ${qtbase_I18N} DESTINATION ${QM_DIR})
    file(GLOB qtkeychain_I18N ${QT_TRANSLATIONS_DIR}/qtkeychain*.qm)
    install(FILES ${qtkeychain_I18N} DESTINATION ${QM_DIR})
endif()

IF(BUILD_UPDATER)
    add_library(updater STATIC ${updater_SRCS})
    target_link_libraries(updater Nextcloud::sync ${updater_DEPS} Qt::Widgets Qt::Svg Qt::Network Qt::Xml)
    target_include_directories(updater PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
    set_target_properties(updater PROPERTIES AUTOMOC ON)
    target_compile_definitions(updater PRIVATE QT_NO_KEYWORDS)
    target_link_libraries(nextcloudCore PUBLIC updater)
endif()

set_target_properties(nextcloud PROPERTIES
        RUNTIME_OUTPUT_DIRECTORY ${BIN_OUTPUT_DIRECTORY}
)

target_link_libraries(nextcloud PRIVATE
    nextcloudCore
    nextcloudGuiSearch
    nextcloudGuiSearchplugin
    nextcloudGuiSharing
    nextcloudGuiSharingplugin
)
target_compile_definitions(nextcloud PRIVATE QT_NO_KEYWORDS)

if(TARGET PkgConfig::CLOUDPROVIDERS)
    message("Building with libcloudproviderssupport")
    target_sources(nextcloudCore PRIVATE cloudproviders/cloudprovidermanager.cpp cloudproviders/cloudproviderwrapper.cpp)

    string(TOLOWER "${APPLICATION_VENDOR}" DBUS_VENDOR)
    string(REGEX REPLACE "[^A-z0-9]" "" DBUS_VENDOR "${DBUS_VENDOR}")
    string(REGEX REPLACE "[^A-z0-9]" "" DBUS_APPLICATION_NAME "${APPLICATION_SHORTNAME}")
    if(NOT DBUS_PREFIX)
        set(DBUS_PREFIX "com")
    endif()
    set(LIBCLOUDPROVIDERS_DBUS_BUS_NAME "${DBUS_PREFIX}.${DBUS_VENDOR}.${DBUS_APPLICATION_NAME}")
    set(LIBCLOUDPROVIDERS_DBUS_OBJECT_PATH "/${DBUS_PREFIX}/${DBUS_VENDOR}/${DBUS_APPLICATION_NAME}")

    configure_file(${CMAKE_CURRENT_SOURCE_DIR}/cloudproviders/cloudproviderconfig.h.in ${CMAKE_CURRENT_BINARY_DIR}/cloudproviderconfig.h)
    target_compile_definitions(nextcloudCore PUBLIC -DWITH_LIBCLOUDPROVIDERS)
    target_link_libraries(nextcloudCore
      PRIVATE
      PkgConfig::CLOUDPROVIDERS
      PkgConfig::GLIB2
      PkgConfig::GIO
    )

    list(APPEND LIBCLOUDPROVIDERS_DESKTOP_IMPLEMENTS "Implements=org.freedesktop.CloudProviders\n")
    list(APPEND LIBCLOUDPROVIDERS_DESKTOP_IMPLEMENTS "[org.freedesktop.CloudProviders]")
    list(APPEND LIBCLOUDPROVIDERS_DESKTOP_IMPLEMENTS "BusName=${LIBCLOUDPROVIDERS_DBUS_BUS_NAME}")
    list(APPEND LIBCLOUDPROVIDERS_DESKTOP_IMPLEMENTS "ObjectPath=${LIBCLOUDPROVIDERS_DBUS_OBJECT_PATH}")
    list(JOIN LIBCLOUDPROVIDERS_DESKTOP_IMPLEMENTS "\n" LIBCLOUDPROVIDERS_DESKTOP_IMPLEMENTS)
endif()

## handle DBUS for Fdo notifications
if( UNIX AND NOT APPLE )
    find_package(Qt${QT_VERSION_MAJOR} ${REQUIRED_QT_VERSION} COMPONENTS DBus)
    target_link_libraries(nextcloudCore PUBLIC Qt::DBus)
    target_compile_definitions(nextcloudCore PUBLIC "USE_FDO_NOTIFICATIONS")

    # libcanberra is the freedesktop event-sound API used to play the
    # incoming-call ringtone. If the dev package is missing, we fall back to
    # a no-op backend so the build still succeeds; distro packaging should
    # treat libcanberra as a soft runtime dependency.
    find_package(PkgConfig)
    if(PkgConfig_FOUND)
        pkg_check_modules(CANBERRA IMPORTED_TARGET libcanberra)
    endif()
    if(CANBERRA_FOUND)
        target_link_libraries(nextcloudCore PRIVATE PkgConfig::CANBERRA)
        target_compile_definitions(nextcloudCore PRIVATE HAVE_LIBCANBERRA)
    else()
        message(STATUS "libcanberra not found; notification sounds will be silent on this build")
    endif()
    target_compile_definitions(nextcloudCore PRIVATE NEXTCLOUD_HAS_NATIVE_SOUND_BACKEND)
endif()

if (APPLE)
    if (BUILD_FILE_PROVIDER_MODULE)
        target_link_libraries(nextcloudCore PUBLIC "-framework UserNotifications -framework FileProvider")
    else()
        target_link_libraries(nextcloudCore PUBLIC "-framework UserNotifications")
    endif()
    target_link_libraries(nextcloudCore PRIVATE "-framework AVFoundation" "-framework AppKit" "-framework Foundation" "-framework Metal" "-framework Network" "-framework QuickLookThumbnailing" "-framework UniformTypeIdentifiers")
    # ServiceManagement for SMAppService, used to register the FinderSync broker login item.
    # src/csync links it too, for utility_mac.mm, but PRIVATE — so it does not propagate here.
    target_link_libraries(nextcloudCore PRIVATE "-framework ServiceManagement")
    target_compile_definitions(nextcloudCore PRIVATE NEXTCLOUD_HAS_NATIVE_SOUND_BACKEND)
endif()

if (WIN32)
    target_link_libraries(nextcloudCore PRIVATE xaudio2)
    target_compile_definitions(nextcloudCore PRIVATE NEXTCLOUD_HAS_NATIVE_SOUND_BACKEND)
endif()

install(TARGETS nextcloud
        RUNTIME DESTINATION bin
        LIBRARY DESTINATION lib
        ARCHIVE DESTINATION lib
        BUNDLE  DESTINATION "."
 )

if (WIN32)
    install(FILES $<TARGET_PDB_FILE:nextcloud> DESTINATION bin OPTIONAL)
endif()

if(BUILD_OWNCLOUD_OSX_BUNDLE AND NOT BUILD_LIBRARIES_ONLY)
    # macdeployqt resolves @rpath dependencies through the executable's run paths,
    # even when -libpath points at the sync libraries. It replaces this path with
    # the bundle's Frameworks directory, so CMake must leave it alone at install time.
    set_target_properties(nextcloud PROPERTIES BUILD_WITH_INSTALL_RPATH TRUE)
    set_property(TARGET nextcloud APPEND PROPERTY INSTALL_RPATH "$<TARGET_FILE_DIR:nextcloudsync>")

    get_target_property (QT_QMAKE_EXECUTABLE Qt::qmake IMPORTED_LOCATION)
    get_filename_component(QT_BIN_DIR "${QT_QMAKE_EXECUTABLE}" DIRECTORY)
    find_program(MACDEPLOYQT_EXECUTABLE macdeployqt HINTS "${QT_BIN_DIR}")
    get_filename_component(MACDEPLOYQT_DIR "${MACDEPLOYQT_EXECUTABLE}" DIRECTORY)

    execute_process(
        COMMAND "${QT_QMAKE_EXECUTABLE}" -query QT_INSTALL_LIBS
        OUTPUT_VARIABLE MACDEPLOYQT_LIB_DIR
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )

    if(CMAKE_BUILD_TYPE MATCHES Debug)
        set(NO_STRIP "-no-strip")
    else()
        set(NO_STRIP "")
    endif()

    if(BUILD_COMMAND_LINE_CLIENT)
        # macdeployqt rewrites the CLI in place. Keep the link dependency on
        # the original so only a rebuilt CLI triggers another deployment.
        set_property(TARGET nextcloud APPEND PROPERTY LINK_DEPENDS "$<TARGET_FILE:nextcloudcmd>")
        add_custom_command(TARGET nextcloud POST_BUILD
            COMMAND
                "${CMAKE_COMMAND}"
                -E
                copy
                "$<TARGET_FILE:nextcloudcmd>"
                "$<TARGET_FILE_DIR:nextcloud>"
            VERBATIM
        )
        set(DEPLOY_CMD_EXECUTABLE "-executable=$<TARGET_FILE_DIR:nextcloud>/$<TARGET_FILE_NAME:nextcloudcmd>")
    else()
        set(DEPLOY_CMD_EXECUTABLE "")
        # The bundle of an incremental build may still contain it from an earlier configuration.
        file(REMOVE "${BIN_OUTPUT_DIRECTORY}/${OWNCLOUD_OSX_BUNDLE}/Contents/MacOS/${APPLICATION_EXECUTABLE}cmd")
    endif()

    add_custom_command(TARGET nextcloud POST_BUILD
        COMMAND "${MACDEPLOYQT_EXECUTABLE}"
        "$<TARGET_FILE_DIR:nextcloud>/../.."
        "-qmldir=${CMAKE_SOURCE_DIR}/src/gui"
        -always-overwrite
        ${DEPLOY_CMD_EXECUTABLE}
        "-libpath=${MACDEPLOYQT_LIB_DIR}"
        "-libpath=${BIN_OUTPUT_DIRECTORY}"
        ${NO_STRIP}
        COMMAND "${CMAKE_COMMAND}"
        -E rm -rf "${BIN_OUTPUT_DIRECTORY}/${OWNCLOUD_OSX_BUNDLE}/Contents/PlugIns/bearer"
        COMMENT "Running macdeployqt..."
        VERBATIM
    )

    # macdeployqt can report unresolved libraries and still exit successfully.
    install(CODE [[
        get_filename_component(bundle "$<TARGET_BUNDLE_DIR:nextcloud>" NAME)
        set(frameworks "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/${bundle}/Contents/Frameworks")
        foreach(library IN ITEMS "$<TARGET_SONAME_FILE_NAME:nextcloudsync>" "$<TARGET_SONAME_FILE_NAME:nextcloud_csync>")
            if(NOT EXISTS "${frameworks}/${library}")
                message(FATAL_ERROR "Missing sync library in the installed bundle: ${frameworks}/${library}")
            endif()
        endforeach()
    ]])
endif()

if(NOT BUILD_OWNCLOUD_OSX_BUNDLE AND NOT WIN32)
    configure_file(${CMAKE_SOURCE_DIR}/mirall.desktop.in
                   ${CMAKE_CURRENT_BINARY_DIR}/${LINUX_APPLICATION_ID}.desktop)
    install(FILES  ${CMAKE_CURRENT_BINARY_DIR}/${LINUX_APPLICATION_ID}.desktop DESTINATION ${CMAKE_INSTALL_DATADIR}/applications )

    configure_file(owncloud.xml.in ${APPLICATION_EXECUTABLE}.xml)
    install(FILES ${CMAKE_CURRENT_BINARY_DIR}/${APPLICATION_EXECUTABLE}.xml DESTINATION ${CMAKE_INSTALL_DATADIR}/mime/packages )

    find_package(SharedMimeInfo)
    if(SharedMimeInfo_FOUND)
        update_xdg_mimetypes( ${CMAKE_INSTALL_DATADIR}/mime/packages )
    endif()
endif()

configure_file(configgui.h.in ${CMAKE_CURRENT_BINARY_DIR}/configgui.h)
