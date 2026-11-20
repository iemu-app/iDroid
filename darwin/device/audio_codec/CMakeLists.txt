# SPDX-License-Identifier: GPL-2.0-or-later
add_library(uml_audio_codec_service STATIC
    service.cpp
    sessions.cpp)
add_library(UML::AudioCodecService ALIAS uml_audio_codec_service)
uml_declare_architecture_target(uml_audio_codec_service device)
target_include_directories(uml_audio_codec_service PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(uml_audio_codec_service PRIVATE UML::AacCodec)
