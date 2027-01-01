cmake_minimum_required(VERSION 3.16)
project(wg_napi)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -fvisibility=hidden -Wall -Wextra")

set(WGCORE_LIB "${CMAKE_CURRENT_SOURCE_DIR}/prebuilt/${OHOS_ARCH}/libwgcore.a")
if(NOT EXISTS "${WGCORE_LIB}")
    message(FATAL_ERROR "Missing Rust static library: ${WGCORE_LIB}. Run scripts/build-rust.ps1 first.")
endif()

add_library(wgcore STATIC IMPORTED GLOBAL)
set_target_properties(wgcore PROPERTIES IMPORTED_LOCATION "${WGCORE_LIB}")

add_library(wg SHARED
    wg_bridge.cpp
    engine_loader.cpp
    napi_init.cpp
)

target_include_directories(wg PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})

target_link_libraries(wg PUBLIC
    wgcore
    ace_napi.z
    hilog_ndk.z
    dl
    m
    c
)
