# The PNG Swift library, shared or static as BUILD_SHARED_LIBS says, installed where the Swift
# resource directory keeps a system's libraries and modules.  LZ77 and Zlib are the installed
# swift-zlib's, found where the compiler finds its own modules, or in search paths given in
# CMAKE_Swift_FLAGS.

option(BUILD_SHARED_LIBS "Build shared libraries" ON)

set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/lib)
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/lib)
set(CMAKE_Swift_MODULE_DIRECTORY ${CMAKE_BINARY_DIR}/swift)

# The Swift resource directory's name for the system: `linux`.
if(NOT SWIFT_SYSTEM_NAME)
    string(TOLOWER "${CMAKE_SYSTEM_NAME}" SWIFT_SYSTEM_NAME)
endif()

# The directory of the resource directory that holds modules for the target's architecture.
# When cross compiling, set this (or CMAKE_SYSTEM_PROCESSOR) to the target's.
if(NOT SWIFT_SYSTEM_ARCH)
    set(SWIFT_SYSTEM_ARCH "${CMAKE_SYSTEM_PROCESSOR}")
endif()

set(SPNG_INSTALL_LIBDIR "lib/swift/${SWIFT_SYSTEM_NAME}" CACHE STRING
    "Where libraries install, under the prefix")
set(SPNG_INSTALL_SWIFTMODULEDIR "${SPNG_INSTALL_LIBDIR}/${SWIFT_SYSTEM_ARCH}" CACHE STRING
    "Where Swift modules install, under the prefix")
set(SPNG_INSTALL_CMODULEDIR "lib/swift" CACHE STRING
    "Where C modules install, each in a directory of its name, under the prefix")

file(GLOB_RECURSE sources CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/Sources/PNG/*.swift)
add_library(PNG ${sources})
set_target_properties(PNG PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES ${CMAKE_Swift_MODULE_DIRECTORY})
target_link_libraries(PNG PUBLIC LZ77 Zlib)

# The CRC-32 instruction's header-only module. PNG is built without library evolution, so
# whatever imports it imports CChecksum as well: it installs beside the Swift modules.
target_include_directories(PNG PRIVATE ${PROJECT_SOURCE_DIR}/Sources/CChecksum/include)
install(FILES
        ${PROJECT_SOURCE_DIR}/Sources/CChecksum/include/module.modulemap
        ${PROJECT_SOURCE_DIR}/Sources/CChecksum/include/spng_checksum.h
    DESTINATION ${SPNG_INSTALL_CMODULEDIR}/CChecksum)

if(SPNG_INLINE_ARRAYS STREQUAL "AUTO")
    file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/inline_array_probe.swift
        "let probe = InlineArray<8, Int32>(repeating: 0)\nlet _ = probe[0]\n")
    execute_process(
        COMMAND ${CMAKE_Swift_COMPILER} -typecheck
            ${CMAKE_CURRENT_BINARY_DIR}/inline_array_probe.swift
        RESULT_VARIABLE SPNG_INLINE_ARRAY_PROBE
        OUTPUT_QUIET ERROR_QUIET)
    if(SPNG_INLINE_ARRAY_PROBE EQUAL 0)
        set(SPNG_INLINE_ARRAYS ON)
    else()
        set(SPNG_INLINE_ARRAYS OFF)
    endif()
endif()
if(SPNG_INLINE_ARRAYS)
    target_compile_definitions(PNG PRIVATE InlineArrays)
endif()

if(SPNG_USE_SYSTEM_ZLIB)
    find_package(ZLIB REQUIRED)
    target_compile_definitions(PNG PRIVATE SystemZlib)
    target_include_directories(PNG PRIVATE ${PROJECT_SOURCE_DIR}/Sources/CSystemZlib)
    target_link_libraries(PNG PUBLIC ZLIB::ZLIB)
    install(FILES
            ${PROJECT_SOURCE_DIR}/Sources/CSystemZlib/module.modulemap
            ${PROJECT_SOURCE_DIR}/Sources/CSystemZlib/shim.h
        DESTINATION ${SPNG_INSTALL_CMODULEDIR}/CSystemZlib)
endif()

install(TARGETS PNG
    ARCHIVE DESTINATION ${SPNG_INSTALL_LIBDIR}
    LIBRARY DESTINATION ${SPNG_INSTALL_LIBDIR}
    RUNTIME DESTINATION bin)
install(FILES
        ${CMAKE_Swift_MODULE_DIRECTORY}/PNG.swiftmodule
        ${CMAKE_Swift_MODULE_DIRECTORY}/PNG.swiftdoc
    DESTINATION ${SPNG_INSTALL_SWIFTMODULEDIR}
    OPTIONAL)
