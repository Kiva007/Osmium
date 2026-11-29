cmake_minimum_required(VERSION 3.22)
project(osmium_mac_engine LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_INSTALL_NAME_DIR "@rpath")

get_filename_component(REPO "${CMAKE_CURRENT_SOURCE_DIR}/../../.." ABSOLUTE)
set(MOBILE "${REPO}/mobile/android/app/src/main/cpp")
set(MBEDTLS "${REPO}/mobile/third_party/mbedtls")
if(NOT EXISTS "${MBEDTLS}/CMakeLists.txt")
    message(FATAL_ERROR "Run git submodule update --init --recursive from the repository root")
endif()

set(ENABLE_TESTING OFF CACHE BOOL "" FORCE)
set(ENABLE_PROGRAMS OFF CACHE BOOL "" FORCE)
set(USE_SHARED_MBEDTLS_LIBRARY OFF CACHE BOOL "" FORCE)
set(USE_STATIC_MBEDTLS_LIBRARY ON CACHE BOOL "" FORCE)
set(MBEDTLS_FATAL_WARNINGS OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_SHARED_LIBRARY OFF CACHE BOOL "" FORCE)
list(LENGTH CMAKE_OSX_ARCHITECTURES OSMIUM_ARCH_COUNT)
if(OSMIUM_ARCH_COUNT GREATER 1)
    # Opus selects architecture-specific sources from a single CPU family.
    set(OPUS_DISABLE_INTRINSICS ON)
endif()
add_subdirectory("${MBEDTLS}" mbedtls EXCLUDE_FROM_ALL)
add_subdirectory("${REPO}/native/deps/opus" opus EXCLUDE_FROM_ALL)

add_library(osmium_mac_engine SHARED
    AppleVideoDecoder.cpp
    "${MOBILE}/MobileCrypto.cpp"
    "${MOBILE}/MobileTransport.cpp"
    "${MOBILE}/VideoReassembler.cpp"
    "${MOBILE}/AndroidAudioEngine.cpp"
    "${MOBILE}/OsmiumMobileApi.cpp"
)
set_target_properties(osmium_mac_engine PROPERTIES CXX_VISIBILITY_PRESET hidden)
target_include_directories(osmium_mac_engine PRIVATE . compat "${MOBILE}" "${REPO}/native/osmium-engine/include")
find_library(AUDIO_TOOLBOX AudioToolbox REQUIRED)
find_library(CORE_FOUNDATION CoreFoundation REQUIRED)
find_library(CORE_MEDIA CoreMedia REQUIRED)
find_library(CORE_VIDEO CoreVideo REQUIRED)
find_library(VIDEO_TOOLBOX VideoToolbox REQUIRED)
target_link_libraries(osmium_mac_engine PRIVATE opus mbedcrypto
    "${AUDIO_TOOLBOX}" "${CORE_FOUNDATION}" "${CORE_MEDIA}" "${CORE_VIDEO}" "${VIDEO_TOOLBOX}")
