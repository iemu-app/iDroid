# Host audio codecs

`uml::audio_codec::Service` is the host end of the Android image's AAC
components (`c2.andarium.aac.decoder` and `.encoder`, the vendor Codec2 store in
[`android/lineage-24/overlay/codec2`](../../../android/lineage-24/overlay/codec2)).
The codecs themselves are the platform's AudioToolbox, behind
`uml::platform::AacDecoder` and `AacEncoder` (`darwin/platform/aac_codec.hpp`).

The guest's store listens on vsock port 5563 and the host connects, since the
[vsock device](../vsock/README.md) refuses connections the guest opens. The
service dials through a connect function the composition gives it: the macOS
launcher with `--audio-codec` (which adds the vsock device) and the iOS runtime
for every Android boot. It dials again, with a growing wait up to ten seconds,
until the guest's store answers, and again when a connection ends; while
connected it sleeps in poll until the guest asks.

## Wire contract

`protocol.hpp` owns the format; the guest's copy is
`overlay/codec2/audio_codec_protocol.hpp`. Each message is a 16-byte
little-endian header (payload size, operation and flags, session, status) and
its payload. The guest numbers its sessions and has at most one request in
flight per session; the host answers every request in order. A session is a
decoder opened from an AudioSpecificConfig or an encoder opened from an object
type, rate, channel count and bitrate, and lives until the guest closes it or
the connection ends.

- Samples are signed 16-bit and interleaved, in WAVE channel order (front left,
  front right, centre, LFE, back, side), which Android uses.
- The decoder takes raw access units and answers each with its samples and the
  decoded rate and channel count; a unit that does not decode answers
  `-EBADMSG` and the session carries on. An SBR stream decodes at its extended
  rate, and AudioToolbox leaves out the SBR decoder's delay at the start.
- The encoder takes samples in pieces of any size and answers with the access
  units they complete; at the end of the stream it also answers with what it
  holds and starts a new stream.

## Tests

`platform-aac-codec` encodes tones and decodes them back (LC, mono, HE-AAC,
5.1) on the host's AudioToolbox; `audio-codec-service` drives the sessions and
a connection over socketpairs. The guest end is verified with an Android
release on the macOS launcher.
