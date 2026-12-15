# veil-browser: the browser kernel process (architecture §10.4, ADR-13).
#
# A thin C++/Objective-C++ layer around CEF's native windowed Alloy rendering.
# It starts CEF, hosts each page inside a non-activating NSWindow, forwards
# DevTools messages, injects input, answers dialogs and prompts as told, exposes
# Chromium's GPU process CAContext ID for zero-copy CALayerHost compositing in
# Veil.app, and encodes on-demand CDP screencast frames to H.264 for video
# watchers and recordings.
# It holds no business logic: task spaces, snapshots, actions and control live in
# Swift (VeilSurfaces).
#
# Build:   Scripts/build-browser.sh   (or `make browser`)
# CEF:     pinned in Scripts/build-browser.sh, fetched into .build/cef/

cmake_minimum_required(VERSION 3.21)
project(veil-browser LANGUAGES C CXX)

if(NOT CEF_ROOT)
  message(FATAL_ERROR "Pass -DCEF_ROOT=<path to the CEF binary distribution>")
endif()
set(PROJECT_ARCH "${CMAKE_OSX_ARCHITECTURES}")
set(USE_SANDBOX ON)
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
add_subdirectory(${CEF_LIBCEF_DLL_WRAPPER_PATH} libcef_dll_wrapper)

set(CEF_TARGET "veil-browser")
set(CEF_HELPER_TARGET "veil-browser_Helper")
set(CEF_HELPER_OUTPUT_NAME "veil-browser Helper")
set(CEF_TARGET_OUT_DIR "${CMAKE_CURRENT_BINARY_DIR}/$<CONFIGURATION>")
if(NOT CMAKE_CONFIGURATION_TYPES)
  set(CEF_TARGET_OUT_DIR "${CMAKE_CURRENT_BINARY_DIR}")
endif()

set(KERNEL_SRCS
  Sources/app.cc
  Sources/app.h
  Sources/channel.cc
  Sources/channel.h
  Sources/encoder.h
  Sources/encoder.mm
  Sources/json.cc
  Sources/json.h
  Sources/kernel.h
  Sources/kernel.mm
  Sources/main_mac.mm
  Sources/page.h
  Sources/page.mm
  Sources/policy.cc
  Sources/policy.h
  Sources/presenter.h
  Sources/presenter.mm
  Sources/protocol.h
)
set(HELPER_SRCS
  Sources/helper_mac.mm
)

list(APPEND CEF_COMPILER_FLAGS -fobjc-arc)
set(CEF_APP "${CEF_TARGET_OUT_DIR}/${CEF_TARGET}.app")
set(EXECUTABLE_NAME "${CEF_TARGET}")
set(PRODUCT_NAME "${CEF_TARGET}")

add_executable(${CEF_TARGET} MACOSX_BUNDLE ${KERNEL_SRCS})
SET_EXECUTABLE_TARGET_PROPERTIES(${CEF_TARGET})
add_dependencies(${CEF_TARGET} libcef_dll_wrapper)
target_link_libraries(${CEF_TARGET} libcef_dll_wrapper ${CEF_STANDARD_LIBS}
  "-framework VideoToolbox" "-framework CoreMedia" "-framework CoreVideo" "-framework CoreFoundation"
  "-framework QuartzCore" "-framework IOSurface" "-framework ImageIO")
set_target_properties(${CEF_TARGET} PROPERTIES
  MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/Resources/Info.plist.in
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC "YES")

# The CEF framework goes into Contents/Frameworks with its symlinks. This is
# COPY_MAC_FRAMEWORK with `ln -sfnh`: plain `ln -sf` follows an existing link to
# a directory on rebuilds and leaves broken nested links behind. Remove any
# prior bundle first so incremental rebuilds stay clean, and accept either a
# flat CEF framework (Spotify builds) or a pre-versioned one (OBS builds).
set(CEF_FRAMEWORK_DIR "${CEF_APP}/Contents/Frameworks/Chromium Embedded Framework.framework")
set(CEF_FRAMEWORK_SRC "${CEF_BINARY_DIR}/Chromium Embedded Framework.framework")
if(EXISTS "${CEF_BINARY_DIR_RELEASE}/Chromium Embedded Framework.framework/Versions/A")
  set(CEF_FRAMEWORK_SRC "${CEF_FRAMEWORK_SRC}/Versions/A")
endif()
add_custom_command(
  TARGET ${CEF_TARGET}
  POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E remove_directory "${CEF_FRAMEWORK_DIR}"
  COMMAND ${CMAKE_COMMAND} -E copy_directory
          "${CEF_FRAMEWORK_SRC}"
          "${CEF_FRAMEWORK_DIR}/Versions/A"
  COMMAND cd "${CEF_FRAMEWORK_DIR}" && ln -sfnh
          "Versions/A/Chromium Embedded Framework"
          "Chromium Embedded Framework"
  COMMAND cd "${CEF_FRAMEWORK_DIR}" && ln -sfnh
          "Versions/A/Libraries"
          "Libraries"
  COMMAND cd "${CEF_FRAMEWORK_DIR}" && ln -sfnh
          "Versions/A/Resources"
          "Resources"
  COMMAND cd "${CEF_FRAMEWORK_DIR}/Versions" && ln -sfnh
          "A"
          "Current"
  VERBATIM)

# Chromium's multi-process model needs one helper bundle per process type.
foreach(_suffix_list ${CEF_HELPER_APP_SUFFIXES})
  string(REPLACE ":" ";" _suffix_list ${_suffix_list})
  list(GET _suffix_list 0 _name_suffix)
  list(GET _suffix_list 1 _target_suffix)
  list(GET _suffix_list 2 _plist_suffix)

  set(_helper_target "${CEF_HELPER_TARGET}${_target_suffix}")
  set(_helper_output_name "${CEF_HELPER_OUTPUT_NAME}${_name_suffix}")

  # One plist per helper; configure_file would share global variables.
  set(_helper_info_plist "${CMAKE_CURRENT_BINARY_DIR}/helper-Info${_target_suffix}.plist")
  file(READ "${CMAKE_CURRENT_SOURCE_DIR}/Resources/helper-Info.plist.in" _plist_contents)
  string(REPLACE "\${EXECUTABLE_NAME}" "${_helper_output_name}" _plist_contents ${_plist_contents})
  string(REPLACE "\${PRODUCT_NAME}" "${_helper_output_name}" _plist_contents ${_plist_contents})
  string(REPLACE "\${BUNDLE_ID_SUFFIX}" "${_plist_suffix}" _plist_contents ${_plist_contents})
  file(WRITE ${_helper_info_plist} ${_plist_contents})

  add_executable(${_helper_target} MACOSX_BUNDLE ${HELPER_SRCS})
  SET_EXECUTABLE_TARGET_PROPERTIES(${_helper_target})
  add_dependencies(${_helper_target} libcef_dll_wrapper)
  target_link_libraries(${_helper_target} libcef_dll_wrapper ${CEF_STANDARD_LIBS})
  set_target_properties(${_helper_target} PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST ${_helper_info_plist}
    OUTPUT_NAME ${_helper_output_name})

  add_dependencies(${CEF_TARGET} "${_helper_target}")
  add_custom_command(
    TARGET ${CEF_TARGET}
    POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_directory
            "${CEF_TARGET_OUT_DIR}/${_helper_output_name}.app"
            "${CEF_APP}/Contents/Frameworks/${_helper_output_name}.app"
    VERBATIM)
endforeach()
