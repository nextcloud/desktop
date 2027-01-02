# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

find_package(Qt6 ${REQUIRED_QT_VERSION} REQUIRED COMPONENTS Test)
add_executable(DocAssetsCaptureTest testcapture.cpp)
target_link_libraries(DocAssetsCaptureTest PRIVATE docAssetsSupport Qt::Test)
target_compile_definitions(DocAssetsCaptureTest PRIVATE QT_NO_KEYWORDS DOC_ASSETS_EXECUTABLE="$<TARGET_FILE:DocAssetsCapture>")
add_dependencies(DocAssetsCaptureTest DocAssetsCapture)
ecm_mark_nongui_executable(DocAssetsCaptureTest)
set_target_properties(DocAssetsCaptureTest PROPERTIES
    AUTOMOC ON
    MACOSX_BUNDLE FALSE
    RUNTIME_OUTPUT_DIRECTORY "${BIN_OUTPUT_DIRECTORY}"
)
add_test(NAME DocAssetsCaptureTest COMMAND DocAssetsCaptureTest)
set_tests_properties(DocAssetsCaptureTest PROPERTIES TIMEOUT 600)
