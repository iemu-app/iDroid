# SPDX-License-Identifier: GPL-2.0-or-later

# The guest's name server, answered through mDNSResponder: the SLiRP
# provider's and the host sockets' alike, with the counters the provider reads
# its outcomes into. A static library keeps it one copy in every final link;
# an emulator archive carries its objects.
add_library(uml_network_dns STATIC
    dns/dns_message.cpp
    dns/dns_resolver.cpp
    slirp/network_counters.cpp)
add_library(UML::NetworkDns ALIAS uml_network_dns)
uml_declare_architecture_target(uml_network_dns device)
target_include_directories(uml_network_dns
    PUBLIC
        ${CMAKE_CURRENT_SOURCE_DIR}/dns
    PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/slirp)
target_link_libraries(uml_network_dns PUBLIC
    UML::Descriptor UML::DeviceSocketPaths)
# The one resolver serves the provider's product and test builds and the host
# sockets, so its wiring checks are in a whole build that has the provider's
# test build, and every target that includes its header sees the same class.
if(UML_BUILD_NETWORK_PROVIDER AND
   (UML_BUILD_TOOLING_TESTS OR UML_BUILD_INTEGRATION_TESTS))
    target_compile_definitions(uml_network_dns PUBLIC
        UML_NETWORK_DNS_TESTING=1)
else()
    target_compile_definitions(uml_network_dns PUBLIC
        UML_NETWORK_DNS_TESTING=0)
endif()

# The bridge's network entries: the frame provider's, the host sockets' and
# the mirrored host network's, which every product that runs a kernel
# resolves.
add_library(uml_network_device OBJECT
    device.cpp
    guest_sockets/forwarder.cpp
    guest_sockets/guest_sockets.cpp
    host_network/host_network.cpp
    host_sockets/host_sockets.cpp
    host_sockets/translation.cpp)
add_library(UML::NetworkDevice ALIAS uml_network_device)
uml_declare_architecture_target(uml_network_device device)
target_include_directories(uml_network_device PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(uml_network_device PUBLIC
    UML::BridgeAbi UML::Descriptor UML::NetworkDns "-framework Network")
target_link_libraries(uml_network_device PRIVATE UML::RunRouting)

# The wire rules of the guest's DNS, of the traffic it may not send to the
# host itself, the counters of its network, and when a connection bound to a
# lost address is reset: functions of bytes, of the host's address table and
# of times, so a unit test links the objects the provider does, without a
# socket or the system resolver.
if(UML_BUILD_NETWORK_PROVIDER OR UML_BUILD_UNIT_TESTS)
    add_library(uml_network_dns_rules STATIC
        slirp/dns_frames.cpp
        slirp/address_reset.cpp
        slirp/host_addresses.cpp)
    add_library(UML::NetworkDnsRules ALIAS uml_network_dns_rules)
    uml_declare_architecture_target(uml_network_dns_rules device)
    target_link_libraries(uml_network_dns_rules PUBLIC UML::NetworkDns)
endif()

# The product provider builds without its test hooks. The SLiRP probes drive
# a test variant that publishes the hooks and the provider's own headers.
function(_uml_add_network_provider TARGET TESTING)
    add_library(${TARGET} STATIC
        slirp/provider.cpp
        slirp/port_forwards.cpp
        slirp/event_loop.cpp
        slirp/frame_queue.cpp)
    uml_declare_architecture_target(${TARGET} device)
    if(TESTING)
        target_include_directories(${TARGET} PUBLIC
            ${CMAKE_CURRENT_SOURCE_DIR}/slirp
            ${CMAKE_CURRENT_SOURCE_DIR}/dns)
        target_compile_definitions(${TARGET} PUBLIC UML_SLIRP_TESTING=1)
    else()
        target_compile_definitions(${TARGET} PRIVATE UML_SLIRP_TESTING=0)
    endif()
    target_include_directories(${TARGET}
        PUBLIC
            ${CMAKE_CURRENT_SOURCE_DIR}/slirp/include
        PRIVATE
            ${CMAKE_CURRENT_SOURCE_DIR}
            ${CMAKE_CURRENT_SOURCE_DIR}/slirp
            ${CMAKE_CURRENT_SOURCE_DIR}/dns)
    target_link_libraries(${TARGET} PUBLIC
        UML::BridgeAbi UML::Descriptor UML::DeviceSocketPaths
        UML::NetworkDnsRules)
    if(TESTING)
        target_link_libraries(${TARGET} PUBLIC
            UML::HostNetworkPathTestVariant)
    else()
        target_link_libraries(${TARGET} PUBLIC UML::HostNetworkPath)
    endif()
    target_link_libraries(${TARGET} PRIVATE
        UML::GuestTimerMask
        UML::ThirdPartySlirp)
    get_target_property(_slirp_includes UML::ThirdPartySlirp
        INTERFACE_INCLUDE_DIRECTORIES)
    foreach(_include IN LISTS _slirp_includes)
        if(EXISTS "${_include}/libslirp.h")
            file(STRINGS "${_include}/libslirp.h" _forward_api
                REGEX "slirp_get_hostfwd_udp_status")
            if(_forward_api)
                target_compile_definitions(${TARGET} PRIVATE
                    UML_SLIRP_FORWARD_API=1)
            endif()
            file(STRINGS "${_include}/libslirp.h" _udp_commit_api
                REGEX "slirp_commit_udp_hostfwd")
            if(_udp_commit_api)
                target_compile_definitions(${TARGET} PRIVATE
                    UML_SLIRP_UDP_COMMIT_API=1)
            endif()
        endif()
    endforeach()
    foreach(_verify IN ITEMS
            uml_dependency_prefix_verify uml_ios_network_prefix_verify)
        if(TARGET ${_verify})
            add_dependencies(${TARGET} ${_verify})
        endif()
    endforeach()
endfunction()

if(UML_BUILD_NETWORK_PROVIDER)
    _uml_add_network_provider(uml_network_provider 0)
    add_library(UML::NetworkProvider ALIAS uml_network_provider)
    if(UML_BUILD_TOOLING_TESTS OR UML_BUILD_INTEGRATION_TESTS)
        _uml_add_network_provider(uml_network_provider_test_variant 1)
    endif()
endif()
