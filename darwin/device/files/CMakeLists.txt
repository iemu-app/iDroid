# SPDX-License-Identifier: GPL-2.0-or-later

# How darwinfs keeps guest files on the host: host names and the attributes of
# guest metadata, which the host directories serve and the Android seeds'
# placement (device/block) writes. A static library keeps it one copy in every
# final link; an emulator archive carries its objects.
add_library(uml_files_host_form STATIC host_form.cpp)
add_library(UML::FilesHostForm ALIAS uml_files_host_form)
uml_declare_architecture_target(uml_files_host_form device)
target_include_directories(uml_files_host_form PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(uml_files_host_form PRIVATE UML::BridgeAbi)

# Host directories: the bridge's darwin_uml_hfs_* entries, which every product
# that runs a kernel resolves.
add_library(uml_files_device OBJECT
    directory_watch.cpp
    host_directories.cpp
    bridge.cpp)
add_library(UML::FilesDevice ALIAS uml_files_device)
uml_declare_architecture_target(uml_files_device device)
target_include_directories(uml_files_device PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(uml_files_device PUBLIC
    UML::BridgeAbi UML::Descriptor UML::DescriptorCeiling UML::FilesHostForm
    UML::NetworkDevice)
# macOS reports a shared directory's changes through FSEvents.
if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    target_link_libraries(uml_files_device PUBLIC "-framework CoreServices")
endif()
