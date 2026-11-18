# SPDX-License-Identifier: GPL-2.0-or-later

if(TARGET uml_files_device)
    add_executable(uml_host_directories_tests host_directories_tests.cpp)
    target_link_libraries(uml_host_directories_tests PRIVATE
        UML::FilesDevice UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME files-host-directories
        COMMAND uml_host_directories_tests
        LABELS files)
endif()
