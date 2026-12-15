# SPDX-FileCopyrightText: 2017 Nextcloud GmbH and Nextcloud contributors
# SPDX-FileCopyrightText: 2014 ownCloud GmbH
# SPDX-License-Identifier: GPL-2.0-or-later
project(cmd)
set(CMAKE_AUTOMOC TRUE)

add_library(cmdCore STATIC
    simplesslerrorhandler.h
    simplesslerrorhandler.cpp
    netrcparser.h
    netrcparser.cpp)

target_link_libraries(cmdCore
  PUBLIC
  Nextcloud::sync
  Qt::Core
  Qt::Network
  )

target_compile_definitions(cmdCore PRIVATE QT_NO_KEYWORDS)

if(UNIX AND NOT APPLE)
  set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -fPIE")
  set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -fPIE")
  set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -pie")
endif()

if(CMAKE_SYSTEM_NAME STREQUAL "FreeBSD")
  set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -L/usr/local/lib")
endif()

if(NOT BUILD_LIBRARIES_ONLY AND BUILD_COMMAND_LINE_CLIENT)
  add_executable(nextcloudcmd
      cmd.h
      cmd.cpp)
  ecm_mark_nongui_executable(nextcloudcmd)
  set_target_properties(nextcloudcmd PROPERTIES RUNTIME_OUTPUT_NAME "${APPLICATION_EXECUTABLE}cmd")

  target_link_libraries(nextcloudcmd cmdCore)
  nextcloud_add_windows_version_resource(nextcloudcmd VFT_APP)

  target_compile_definitions(nextcloudcmd PRIVATE QT_NO_KEYWORDS)

  if(BUILD_GUI)
    # Account provisioning mode (--userid/--serverurl/...) reuses
    # AccountManager/FolderMan/AccountSetupCommandLineManager from the GUI
    # library, so it is only available in GUI builds.
    target_link_libraries(nextcloudcmd nextcloudCore)
    target_compile_definitions(nextcloudcmd PRIVATE BUILD_GUI)
  endif()

  if(BUILD_OWNCLOUD_OSX_BUNDLE)
    set_target_properties(nextcloudcmd PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY "${BIN_OUTPUT_DIRECTORY}/${OWNCLOUD_OSX_BUNDLE}/Contents/MacOS")
  else()
    set_target_properties(nextcloudcmd PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY ${BIN_OUTPUT_DIRECTORY})

    install(TARGETS nextcloudcmd
	  RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
	  LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
	  ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR})
    if (WIN32)
      install(FILES $<TARGET_PDB_FILE:nextcloudcmd> DESTINATION bin OPTIONAL)
    endif()
  endif()

  add_executable(nextcloud-e2ee-verify
      e2ee_verify_metadata.cpp)
  ecm_mark_nongui_executable(nextcloud-e2ee-verify)

  target_link_libraries(nextcloud-e2ee-verify
      Qt::Core
      Qt::Network
      OpenSSL::Crypto
      ZLIB::ZLIB)

  target_compile_definitions(nextcloud-e2ee-verify PRIVATE OPENSSL_SUPPRESS_DEPRECATED)

  if(BUILD_OWNCLOUD_OSX_BUNDLE)
    set_target_properties(nextcloud-e2ee-verify PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY "${BIN_OUTPUT_DIRECTORY}/${OWNCLOUD_OSX_BUNDLE}/Contents/MacOS")
  else()
    set_target_properties(nextcloud-e2ee-verify PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY ${BIN_OUTPUT_DIRECTORY})

    install(TARGETS nextcloud-e2ee-verify
      RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
  endif()
endif()
