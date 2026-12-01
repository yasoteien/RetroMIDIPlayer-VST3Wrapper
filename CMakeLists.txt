# Retro MIDI Player の AUv3 を VST3 しか読まない DAW（Cubase など）から使うためのラッパー。
# VST3 SDK は external/vst3sdk に clone しておく（README の「ビルド」を参照）。
cmake_minimum_required(VERSION 3.25)

# 配置先の下限は、呼び出す AU（Retro MIDI Player）に合わせて macOS 14.0
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0" CACHE STRING "macOS の配置先の下限")
# Apple Silicon と Intel の両方（Makefiles 生成器では SDK の関数が効かないので、ここで決める）
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "作るアーキテクチャ")

# SDK の付属物は要る物だけにする（ディスクとビルド時間の節約）
set(SMTG_ENABLE_VST3_PLUGIN_EXAMPLES OFF CACHE BOOL "" FORCE)
set(SMTG_ENABLE_VSTGUI_SUPPORT OFF CACHE BOOL "" FORCE)
set(SMTG_ENABLE_AUV2_BUILDS OFF CACHE BOOL "" FORCE)
# ~/Library/Audio/Plug-Ins/VST3 へ build/ を指すリンクを作らない（配置は手で ditto する）
set(SMTG_CREATE_PLUGIN_LINK OFF CACHE BOOL "" FORCE)
# ビルド後に SDK の validator を走らせる
set(SMTG_RUN_VST_VALIDATOR ON CACHE BOOL "" FORCE)

# 版の正本はここ1か所。Info.plist とファクトリの版はここから作る
project(RetroMIDIVST3Wrapper
    VERSION 1.0.0
    LANGUAGES C CXX OBJC OBJCXX
)

# 試験用: 呼び出す AU の識別子をわざと存在しない値に変え、「AU が見つからない時の画面」を出す。
# 配る物では必ず OFF のまま。試す時は別のビルドディレクトリで作る（README の「ビルド」を参照）。
option(RMW_TEST_MISSING_AU "AU が見つからない経路を試すための試験ビルド（配布しない）" OFF)

set(vst3sdk_SOURCE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/external/vst3sdk")
if(NOT EXISTS "${vst3sdk_SOURCE_DIR}/CMakeLists.txt")
    message(FATAL_ERROR "VST3 SDK がありません。README の手順で external/vst3sdk に clone してください。")
endif()

add_subdirectory(${vst3sdk_SOURCE_DIR} ${PROJECT_BINARY_DIR}/vst3sdk)
smtg_enable_vst3_sdk()

set(target RetroMIDIVST3Wrapper)

set(wrapper_sources
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/vst/vstsinglecomponenteffect.cpp
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/vst/vstsinglecomponenteffect.h
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/common/pluginview.cpp
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/common/pluginview.h
    source/wrapper_ids.h
    source/wrapper_log.h
    source/wrapper_log.mm
    source/au_host.h
    source/au_host.mm
    source/wrapper_processor.h
    source/wrapper_processor.cpp
    source/wrapper_view.h
    source/wrapper_view.mm
    source/wrapper_entry.cpp
)

# バンドルのファイル名は空白・括弧を避ける（表示名はファクトリ側で "Retro MIDI Player (VST3 Wrapper)"）
smtg_add_vst3plugin(${target}
    PACKAGE_NAME "RetroMIDIPlayerVST3Wrapper"
    SOURCES_LIST ${wrapper_sources}
)

target_compile_features(${target} PUBLIC cxx_std_17)
target_compile_definitions(${target} PRIVATE
    RMW_VERSION_STR="${PROJECT_VERSION}"
    RMW_TEST_MISSING_AU=$<BOOL:${RMW_TEST_MISSING_AU}>
)

# 自分のソースだけ警告を厳しめにする（SDK のソースには掛けない）
set_source_files_properties(
    source/wrapper_processor.cpp
    source/wrapper_entry.cpp
    PROPERTIES COMPILE_OPTIONS "-Wall;-Wextra"
)
# Objective-C++ の部分は ARC で書いている（CMake は自動では付けない）
set_source_files_properties(
    source/wrapper_log.mm
    source/au_host.mm
    source/wrapper_view.mm
    PROPERTIES COMPILE_OPTIONS "-fobjc-arc;-Wall;-Wextra"
)

target_link_libraries(${target}
    PRIVATE
        sdk
        "-framework Foundation"
        "-framework AppKit"
        "-framework AudioToolbox"
        "-framework AVFoundation"
        "-framework CoreAudio"
        "-framework CoreAudioKit"
)

smtg_target_set_bundle(${target}
    BUNDLE_IDENTIFIER "jp.retromidi.player.vst3wrapper"
    COMPANY_NAME "Retro MIDI"
)
# Makefiles 生成器では上の関数が Info.plist を埋めないので、自前の雛形を使う（識別子・名前・版・BNDL）
set_target_properties(${target} PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/resource/Info.plist.in"
    MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}"
)

# 通し試験（validator が通さない MIDI・CC・状態・画面を通す）。明示した時だけビルドする:
#   cmake --build build --target smoketest
add_executable(smoketest EXCLUDE_FROM_ALL
    tests/smoketest.mm
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/vst/hosting/module_mac.mm
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/vst/hosting/plugprovider.cpp
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/common/memorystream.cpp
)
set_source_files_properties(
    tests/smoketest.mm
    ${vst3sdk_SOURCE_DIR}/public.sdk/source/vst/hosting/module_mac.mm
    PROPERTIES COMPILE_OPTIONS "-fobjc-arc"
)
# 試験はラッパーのパラメータ番号の決まり（wrapper_ids.h）を使う
target_include_directories(smoketest PRIVATE source)
target_compile_definitions(smoketest PRIVATE
    RMW_VERSION_STR="${PROJECT_VERSION}"
    RMW_TEST_MISSING_AU=$<BOOL:${RMW_TEST_MISSING_AU}>
)
target_compile_features(smoketest PUBLIC cxx_std_17)
target_link_libraries(smoketest
    PRIVATE
        sdk_hosting
        "-framework Foundation"
        "-framework AppKit"
)
