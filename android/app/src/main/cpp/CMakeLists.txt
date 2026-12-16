cmake_minimum_required(VERSION 3.22)
project(wife C CXX)
set(CMAKE_CXX_STANDARD 17)
set(THIRD ${CMAKE_CURRENT_LIST_DIR}/../../../../third_party)

# libopus: his microphone and her voice during a call
add_subdirectory(${THIRD}/opus opus EXCLUDE_FROM_ALL)
target_compile_options(opus PRIVATE $<$<CONFIG:Debug>:-O2>)

add_library(wife SHARED wife.cpp)
target_link_libraries(wife opus)
