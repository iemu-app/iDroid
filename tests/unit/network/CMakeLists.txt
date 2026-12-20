# SPDX-License-Identifier: GPL-2.0-or-later

if(TARGET uml_network_dns_rules)
    add_executable(uml_dns_rules_tests dns_rules_tests.cpp)
    target_include_directories(
        uml_dns_rules_tests
        PRIVATE
            ${PROJECT_SOURCE_DIR}/darwin/device/network/slirp
            ${PROJECT_SOURCE_DIR}/darwin/device/network/dns
    )
    target_link_libraries(uml_dns_rules_tests PRIVATE UML::NetworkDnsRules)
    uml_add_unit_test(NAME network-dns-rules
        COMMAND uml_dns_rules_tests
        LABELS network;slirp
    )
endif()

if(TARGET uml_network_device)
    add_executable(uml_host_sockets_tests host_sockets_tests.cpp)
    target_include_directories(
        uml_host_sockets_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network
    )
    target_link_libraries(uml_host_sockets_tests PRIVATE UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME network-host-sockets
        COMMAND uml_host_sockets_tests
        LABELS network
    )
endif()

if(TARGET uml_network_device)
    add_executable(uml_host_network_tests host_network_tests.cpp)
    target_include_directories(
        uml_host_network_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network
    )
    target_link_libraries(uml_host_network_tests PRIVATE UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME network-host-network
        COMMAND uml_host_network_tests
        LABELS network
    )
endif()

# What the guest's network counts: a resolver error's class and the DHCP and
# TCP set-up read off the provider's frames.
if(TARGET uml_network_dns_rules)
    add_executable(uml_network_counters_tests network_counters_tests.cpp)
    target_include_directories(
        uml_network_counters_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network/slirp
    )
    target_link_libraries(uml_network_counters_tests PRIVATE UML::NetworkDnsRules)
    uml_add_unit_test(NAME network-counters
        COMMAND uml_network_counters_tests
        LABELS network;slirp
    )
endif()

# What keeps the guest off the host itself: the table of the host's addresses,
# the frames the provider refuses because they address one of them, and the
# frames that make it look the table up again.
if(TARGET uml_network_dns_rules)
    add_executable(uml_host_isolation_tests host_isolation_tests.cpp)
    target_include_directories(
        uml_host_isolation_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network/slirp
    )
    target_link_libraries(uml_host_isolation_tests PRIVATE UML::NetworkDnsRules)
    uml_add_unit_test(NAME network-host-isolation-rules
        COMMAND uml_host_isolation_tests
        LABELS network;slirp
    )
endif()

# When a guest connection bound to an address the host lost is reset: the hold
# a report of a carried path starts, and which host sockets are bound to a lost
# address.
if(TARGET uml_network_dns_rules)
    add_executable(uml_address_reset_tests address_reset_tests.cpp)
    target_include_directories(
        uml_address_reset_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network/slirp
    )
    target_link_libraries(uml_address_reset_tests PRIVATE UML::NetworkDnsRules)
    uml_add_unit_test(NAME network-address-reset-rules
        COMMAND uml_address_reset_tests
        LABELS network;slirp
    )
endif()

# Guest sockets' host side: the table driven as the kernel drives it, with a
# socket pair or a loopback forward's connection as the host's descriptor.
if(TARGET uml_network_device)
    add_executable(uml_guest_sockets_tests guest_sockets_tests.cpp)
    target_include_directories(
        uml_guest_sockets_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network
    )
    target_link_libraries(uml_guest_sockets_tests PRIVATE UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME network-guest-sockets
        COMMAND uml_guest_sockets_tests
        LABELS network
    )
endif()

# Port forwards into a guest's own network: the saved list's rules and the
# run's host socket table driven as the kernel's proxy drives it, with clients
# on this machine's loopback.
if(TARGET uml_network_device)
    add_executable(uml_port_forwards_tests port_forwards_tests.cpp)
    target_include_directories(
        uml_port_forwards_tests
        PRIVATE ${PROJECT_SOURCE_DIR}/darwin/device/network
    )
    target_link_libraries(uml_port_forwards_tests PRIVATE UML::NetworkDevice UML::RunRouting)
    uml_add_unit_test(NAME network-port-forwards
        COMMAND uml_port_forwards_tests
        LABELS network
    )
endif()
