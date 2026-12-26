cmake_minimum_required(VERSION 3.14)
project(velum_windows_tests LANGUAGES CXX)

# Exercise the exact reader used by the runner, without a Flutter engine.
add_executable(qr_file_test qr_file_test.cpp ../runner/qr_file.cpp)
# std::filesystem::path::u8string() returns a different type in C++20.
set_target_properties(qr_file_test PROPERTIES CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON)
target_compile_definitions(qr_file_test PRIVATE UNICODE _UNICODE)
if(MSVC)
  target_compile_options(qr_file_test PRIVATE /W4 /WX /EHsc)
endif()
target_link_libraries(qr_file_test PRIVATE ntdll)
enable_testing()
add_test(NAME local_qr_handles COMMAND qr_file_test)
