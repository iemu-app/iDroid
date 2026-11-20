# SPDX-License-Identifier: GPL-2.0-or-later

# The service's protocol and sessions over socketpairs, with the host's
# AudioToolbox codecs; no guest is involved.
add_executable(uml_audio_codec_service_tests audio_codec_service_tests.cpp)
target_link_libraries(uml_audio_codec_service_tests PRIVATE UML::AudioCodecService UML::AacCodec)
uml_add_unit_test(NAME audio-codec-service
    COMMAND uml_audio_codec_service_tests
    LABELS "device;audio")
