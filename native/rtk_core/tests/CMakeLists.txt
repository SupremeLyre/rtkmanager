add_executable(rtk_core_tests test_main.cpp)
target_link_libraries(rtk_core_tests PRIVATE rtk_core)
if(WIN32)
  target_link_libraries(rtk_core_tests PRIVATE ws2_32)
endif()
if(MSVC)
  target_compile_options(rtk_core_tests PRIVATE /W4 /utf-8 /EHsc)
  target_compile_definitions(rtk_core_tests PRIVATE NOMINMAX _CRT_SECURE_NO_WARNINGS)
else()
  target_compile_options(rtk_core_tests PRIVATE -Wall -Wextra)
  find_package(Threads REQUIRED)
  target_link_libraries(rtk_core_tests PRIVATE Threads::Threads)
endif()
add_custom_command(TARGET rtk_core_tests POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    $<TARGET_FILE:rtk_core> $<TARGET_FILE_DIR:rtk_core_tests>)
add_test(NAME rtk_core_tests COMMAND rtk_core_tests)

add_executable(rtk_core_bench bench_main.cpp)
target_link_libraries(rtk_core_bench PRIVATE rtk_core)
if(MSVC)
  target_compile_options(rtk_core_bench PRIVATE /O2 /utf-8 /EHsc)
  target_compile_definitions(rtk_core_bench PRIVATE NOMINMAX _CRT_SECURE_NO_WARNINGS)
else()
  target_compile_options(rtk_core_bench PRIVATE -O3)
endif()
add_custom_command(TARGET rtk_core_bench POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    $<TARGET_FILE:rtk_core> $<TARGET_FILE_DIR:rtk_core_bench>)
