cmake_minimum_required(VERSION 3.16)
project(metal_virtio VERSION 1.0.0 LANGUAGES C)

include(GNUInstallDirs)
include(CTest)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)

set(MV_SOURCES
    src/mv_error.c
    src/mv_wire.c
    src/mv_virtio.c
    src/mv_api.c
)

find_package(Threads REQUIRED)

add_library(metal_virtio_static STATIC ${MV_SOURCES})
set_target_properties(metal_virtio_static PROPERTIES OUTPUT_NAME metal_virtio POSITION_INDEPENDENT_CODE ON)
target_include_directories(metal_virtio_static
    PUBLIC  $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
            $<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>
    PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src
)
target_compile_options(metal_virtio_static PRIVATE -Wall -Wextra -Werror -Wpedantic)
target_link_libraries(metal_virtio_static PUBLIC Threads::Threads)

add_library(metal_virtio SHARED ${MV_SOURCES})
set_target_properties(metal_virtio PROPERTIES VERSION ${PROJECT_VERSION} SOVERSION 1)
target_include_directories(metal_virtio
    PUBLIC  $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
            $<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>
    PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src
)
target_compile_options(metal_virtio PRIVATE -Wall -Wextra -Werror -Wpedantic)
target_link_libraries(metal_virtio PUBLIC Threads::Threads)

set(PREFIX "${CMAKE_INSTALL_PREFIX}")
set(LIBDIR "${CMAKE_INSTALL_FULL_LIBDIR}")
set(INCLUDEDIR "${CMAKE_INSTALL_FULL_INCLUDEDIR}")
set(VERSION "${PROJECT_VERSION}")
configure_file(metal-virtio.pc.in "${CMAKE_CURRENT_BINARY_DIR}/metal-virtio.pc" @ONLY)

if(BUILD_TESTING)
    add_executable(test_c11_header tests/test_c11_header.c)
    target_compile_options(test_c11_header PRIVATE -Wall -Wextra -Werror -Wpedantic)
    target_link_libraries(test_c11_header PRIVATE metal_virtio_static)
    add_test(NAME c11_header COMMAND test_c11_header)

    add_executable(test_unit tests/test_unit.c)
    target_include_directories(test_unit PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src)
    target_compile_options(test_unit PRIVATE -Wall -Wextra -Werror -Wpedantic)
    target_link_libraries(test_unit PRIVATE metal_virtio_static)
    add_test(NAME unit COMMAND test_unit)

    add_executable(test_conformance tests/test_conformance.c)
    target_compile_options(test_conformance PRIVATE -Wall -Wextra -Werror -Wpedantic)
    target_link_libraries(test_conformance PRIVATE metal_virtio_static)
endif()

install(TARGETS metal_virtio metal_virtio_static
    ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}
    LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
)
install(FILES include/metal_virtio.h DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/metal-virtio.pc"
    DESTINATION "${CMAKE_INSTALL_LIBDIR}/pkgconfig"
)
