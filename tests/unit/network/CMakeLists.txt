# SPDX-License-Identifier: GPL-2.0-or-later

if(TARGET uml_network_dns_rules)
    add_executable(uml_dns_rules_tests dns_rules_tests.cpp)
    target_include_directories(uml_dns_rules_tests PRIVATE
        ${PROJECT_SOURCE_DIR}/darwin/device/network/slirp
        ${PROJECT_SOURCE_DIR}/darwin/device/network/dns)
    target_link_libraries(uml_dns_rules_tests PRIVATE UML::NetworkDnsRules)
    uml_add_unit_test(NAME network-dns-rules
        COMMAND uml_dns_rules_tests
        LABELS network;slirp)
endif()

if(TARGET uml_network_device)
    add_executable(uml_host_sockets_tests host_sockets_tests.cpp)
    target_include_directories(uml_host_sockets_tests PRIVATE
        ${PROJECT_SOURCE_DIR}/darwin/device/network)
    target_link_libraries(uml_host_sockets_tests PRIVATE
        UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME network-host-sockets
        COMMAND uml_host_sockets_tests
        LABELS network)
endif()

if(TARGET uml_network_device)
    add_executable(uml_host_network_tests host_network_tests.cpp)
    target_include_directories(uml_host_network_tests PRIVATE
        ${PROJECT_SOURCE_DIR}/darwin/device/network)
    target_link_libraries(uml_host_network_tests PRIVATE
        UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME network-host-network
        COMMAND uml_host_network_tests
        LABELS network)
endif()
