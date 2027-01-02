cmake_minimum_required(VERSION 3.14)
project(rtk_core LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  set(RTK_CORE_IS_TOP_LEVEL ON)
else()
  set(RTK_CORE_IS_TOP_LEVEL OFF)
endif()

option(RTK_CORE_BUILD_TESTS "Build rtk_core native tests and benchmarks" ${RTK_CORE_IS_TOP_LEVEL})

add_library(rtk_core SHARED
  third_party/yyjson/yyjson.c
  src/c_api.cpp
  src/coords.cpp
  src/imu_parser.cpp
  src/imu_history.cpp
  src/imu_batch_decode.cpp
  src/imu_file_builder.cpp
  src/nmea_position.cpp
  src/truth_parser.cpp
  src/accuracy_engine.cpp
  src/protocols.cpp
  src/trajectory_culler.cpp
  src/tls_socket.cpp
  src/serial_engine.cpp
  src/ntrip_client.cpp
  src/firmware_updater.cpp
  src/mqtt_fix_parser.cpp
  src/mqtt_client.cpp
  src/log_archive.cpp
  src/ble_stm32_helpers.cpp
  src/mqtt_store.cpp
  src/chart_decimator.cpp
  src/serial_terminal.cpp
)

if(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND NOT ANDROID)
  target_sources(rtk_core PRIVATE src/serial_linux_baud.cpp)
endif()

target_include_directories(rtk_core
  PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
  PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${CMAKE_CURRENT_SOURCE_DIR}/third_party/yyjson"
)

target_compile_definitions(rtk_core PRIVATE RTK_CORE_EXPORTS)
target_compile_features(rtk_core PUBLIC cxx_std_20)

if(MSVC)
  target_compile_options(rtk_core PRIVATE
    $<$<COMPILE_LANGUAGE:CXX>:/W4 /wd4100 /EHsc /utf-8>
    $<$<NOT:$<CONFIG:Debug>>:/O2>
  )
  set_source_files_properties(third_party/yyjson/yyjson.c PROPERTIES
    COMPILE_OPTIONS "/W0;/utf-8"
  )
  target_compile_definitions(rtk_core PRIVATE
    NOMINMAX
    _CRT_SECURE_NO_WARNINGS
    UNICODE
    _UNICODE
  )
else()
  target_compile_options(rtk_core PRIVATE
    $<$<COMPILE_LANGUAGE:CXX>:-Wall -Wextra -Wno-unused-parameter -fvisibility=hidden>
    $<$<COMPILE_LANGUAGE:C>:-fvisibility=hidden>
    $<$<NOT:$<CONFIG:Debug>>:-O3>
  )
  set_source_files_properties(third_party/yyjson/yyjson.c PROPERTIES
    COMPILE_OPTIONS "-w"
  )
  target_compile_definitions(rtk_core PRIVATE
    $<$<NOT:$<CONFIG:Debug>>:NDEBUG>
  )
  find_package(Threads REQUIRED)
  target_link_libraries(rtk_core PRIVATE Threads::Threads)
  if(UNIX AND NOT APPLE AND NOT ANDROID)
    target_link_libraries(rtk_core PRIVATE m)
  endif()
endif()

if(WIN32)
  target_link_libraries(rtk_core PRIVATE ws2_32 secur32 crypt32 advapi32)
elseif(UNIX AND NOT ANDROID)
  find_package(OpenSSL QUIET)
  if(OpenSSL_FOUND)
    target_link_libraries(rtk_core PRIVATE OpenSSL::SSL OpenSSL::Crypto)
    target_compile_definitions(rtk_core PRIVATE RTK_HAS_OPENSSL=1)
  endif()
endif()

set_target_properties(rtk_core PROPERTIES
  CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN YES
  POSITION_INDEPENDENT_CODE ON
)

if(RTK_CORE_BUILD_TESTS)
  enable_testing()
  add_subdirectory(tests)
endif()
