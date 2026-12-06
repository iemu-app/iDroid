# SPDX-License-Identifier: GPL-2.0-or-later

# A small Android release that android/lineage-24/tools/ubd-disk.py assembles
# from the tracked disk policy, so the host's layout parser and partition
# table check are tested against the producer's own output.
set(_uml_android_fixture_dir ${CMAKE_CURRENT_BINARY_DIR}/android-release-fixture)
set(_uml_android_producer_root ${PROJECT_SOURCE_DIR}/android/lineage-24)
set(_uml_android_fixture_files
    ${_uml_android_fixture_dir}/release/guest/system.img
    ${_uml_android_fixture_dir}/release/guest/partition-layout.json
    ${_uml_android_fixture_dir}/release/boot/kernel-command-line.txt)
add_custom_command(
    OUTPUT ${_uml_android_fixture_files}
    COMMAND ${Python3_EXECUTABLE} -B
        ${PROJECT_SOURCE_DIR}/tests/support/android/android_release_fixture.py
        --android-root ${_uml_android_producer_root}
        --output ${_uml_android_fixture_dir}
    DEPENDS ${PROJECT_SOURCE_DIR}/tests/support/android/android_release_fixture.py
        ${_uml_android_producer_root}/tools/ubd-disk.py
        ${_uml_android_producer_root}/support/image/disk-policy.json
    COMMENT "Assembling the Android release fixture"
    VERBATIM)
add_custom_target(uml_android_release_fixture
    DEPENDS ${_uml_android_fixture_files})

add_executable(uml_android_boot_tests android_boot_tests.cpp)
target_link_libraries(uml_android_boot_tests PRIVATE UML::AndroidBoot)
add_dependencies(uml_android_boot_tests uml_android_release_fixture)
uml_add_unit_test(NAME android-partition-boot-selection
    COMMAND uml_android_boot_tests ${_uml_android_fixture_dir}
    LABELS android;device)

add_executable(uml_boot_initramfs_tests boot_initramfs_tests.cpp)
target_link_libraries(uml_boot_initramfs_tests PRIVATE UML::BootInitramfs)
uml_add_unit_test(NAME boot-initramfs-archive
    COMMAND uml_boot_initramfs_tests
    LABELS boot;device)

# The installation's identity: the serial number and eth0 address, the file that
# keeps them beside the data folder, and when a start keeps, makes or replaces
# the file.
add_executable(uml_android_identity_tests android_identity_tests.cpp)
target_link_libraries(uml_android_identity_tests PRIVATE UML::AndroidBoot)
uml_add_unit_test(NAME android-installation-identity
    COMMAND uml_android_identity_tests
    LABELS android;device)

# What a release says it is, as a launch states it to the emulator so that an
# ahead-of-time blob runs only with the release it was made from.
add_executable(uml_android_release_identity_tests
    android_release_identity_tests.cpp)
target_link_libraries(uml_android_release_identity_tests PRIVATE UML::AndroidBoot)
add_dependencies(uml_android_release_identity_tests uml_android_release_fixture)
uml_add_unit_test(NAME android-release-identity
    COMMAND uml_android_release_identity_tests ${_uml_android_fixture_dir}
    LABELS android;device)

# The seeds a release places in a guest's data folder: the manifest, the
# placement table, the host's record and marks, the guest's metadata and labels,
# recovery, erase, both name forms and the copy of a release file.
add_executable(uml_android_seeds_tests android_seeds_tests.cpp)
target_link_libraries(uml_android_seeds_tests PRIVATE UML::AndroidBoot)
uml_add_unit_test(NAME android-seeds-placement
    COMMAND uml_android_seeds_tests
    LABELS android;device)
