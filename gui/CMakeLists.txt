# The DSPMonitor control app for Linux and Windows: edits the engine's
# configuration and shows its state, levels and spectrum through the shared
# control block (../Sources/CDSPShared).
cmake_minimum_required(VERSION 3.20)
project(dspmonitor-gui LANGUAGES C CXX)

if(APPLE)
    # Development builds only: macOS has its own app.
    enable_language(OBJCXX)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_AUTOUIC ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(ENABLE_PCH "Precompile the Qt and standard headers" ON)

# Local builds are tuned for this machine's CPU; GitHub Actions builds stay
# portable, since what they build is published.
if("$ENV{GITHUB_ACTIONS}" STREQUAL "true")
    set(NATIVE_ARCH_DEFAULT OFF)
else()
    set(NATIVE_ARCH_DEFAULT ON)
endif()
option(NATIVE_ARCH "Optimize for the CPU of the build machine" ${NATIVE_ARCH_DEFAULT})

find_package(Qt6 REQUIRED COMPONENTS Core Widgets Network Concurrent Multimedia)
find_package(Threads REQUIRED)

set(SHARED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/CDSPShared")

file(GLOB_RECURSE SOURCES
    "${CMAKE_CURRENT_SOURCE_DIR}/*.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/*.h"
    "${CMAKE_CURRENT_SOURCE_DIR}/resources/*.qrc")
list(APPEND SOURCES "${SHARED_DIR}/DSPSharedState.c")

if(APPLE)
    list(APPEND SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/utils/MacUtils.mm")
elseif(WIN32)
    list(APPEND SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/resources/app.rc")
endif()

add_executable(dspmonitor-gui WIN32 ${SOURCES})
target_include_directories(dspmonitor-gui PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}" "${SHARED_DIR}/include")
target_link_libraries(dspmonitor-gui PRIVATE
    Qt6::Core Qt6::Widgets Qt6::Network Qt6::Concurrent Qt6::Multimedia Threads::Threads)

if(APPLE)
    target_link_libraries(dspmonitor-gui PRIVATE "-framework Cocoa" "-framework AVFoundation")
elseif(WIN32)
    # The shared block's security descriptor.
    target_link_libraries(dspmonitor-gui PRIVATE advapi32 ole32)
    set_target_properties(dspmonitor-gui PROPERTIES OUTPUT_NAME "DSPMonitor")
elseif(UNIX)
    target_link_libraries(dspmonitor-gui PRIVATE rt)
endif()

if(NATIVE_ARCH)
    if(MSVC)
        # MSVC has no option for the build machine's CPU.
        message(STATUS "NATIVE_ARCH: MSVC cannot target the build machine's CPU; using its default")
    else()
        include(CheckCXXCompilerFlag)
        check_cxx_compiler_flag("-march=native" HAVE_MARCH_NATIVE)
        if(HAVE_MARCH_NATIVE)
            target_compile_options(dspmonitor-gui PRIVATE -march=native)
        else()
            check_cxx_compiler_flag("-mcpu=native" HAVE_MCPU_NATIVE)
            if(HAVE_MCPU_NATIVE)
                target_compile_options(dspmonitor-gui PRIVATE -mcpu=native)
            endif()
        endif()
    endif()
endif()

# The Visual Studio generator compiles one target's files one at a time
# unless asked to spread them over the CPU's threads.
if(MSVC AND CMAKE_GENERATOR MATCHES "Visual Studio")
    target_compile_options(dspmonitor-gui PRIVATE /MP)
endif()

if(ENABLE_PCH)
    target_precompile_headers(dspmonitor-gui PRIVATE
        "$<$<COMPILE_LANGUAGE:CXX>:<QtCore>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<QtGui>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<QtWidgets>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<vector>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<string>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<memory>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<functional>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<optional>>"
        "$<$<COMPILE_LANGUAGE:CXX>:<algorithm>>")
    set_source_files_properties("${SHARED_DIR}/DSPSharedState.c" PROPERTIES SKIP_PRECOMPILE_HEADERS ON)
    if(APPLE)
        set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/utils/MacUtils.mm"
            PROPERTIES SKIP_PRECOMPILE_HEADERS ON)
    endif()
endif()

if(UNIX AND NOT APPLE)
    include(GNUInstallDirs)
    install(TARGETS dspmonitor-gui RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
    install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/cmake/dspmonitor-gui.desktop"
        DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
    install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/resources/icons/app.png"
        DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/256x256/apps
        RENAME dspmonitor-gui.png)
endif()
