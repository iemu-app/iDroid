# SPDX-License-Identifier: GPL-2.0-or-later

# Host directories: the bridge's darwin_uml_hfs_* entries, which every product
# that runs a kernel resolves.
add_library(uml_files_device OBJECT
    host_directories.cpp
    bridge.cpp)
add_library(UML::FilesDevice ALIAS uml_files_device)
uml_declare_architecture_target(uml_files_device device)
target_include_directories(uml_files_device PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(uml_files_device PUBLIC
    UML::BridgeAbi UML::Descriptor UML::DescriptorCeiling UML::NetworkDevice)
