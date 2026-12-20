cmake_minimum_required(VERSION 3.22.1)
project(roi_native)

add_library(roi_native SHARED roi_native.cpp)
target_compile_options(roi_native PRIVATE -O3)
