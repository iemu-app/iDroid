# Private Virtio-input registration notice

`virtio_input_uml.h` owns the private extension of the Virtio-input device used
by the host's hot-pluggable hardware keyboard, mouse, and pointer
([`darwin/device/input`](../../../darwin/device/input/README.md)). It is
independent of the public API and the host/kernel bridge ABI, and the wire is
the same for every maintained kernel slice.

The host plugs and unplugs these devices while the guest runs by raising a
Virtio configuration change; a device with no reported event types has no guest
input device. Because the host reports a device as unplugged until the driver
posts its first event buffer, the driver posts event buffers at probe even when
no input device is registered, re-reads all event bitmaps on every
configuration change, and sends `VIRTIO_INPUT_UML_EV_NOTICE`
(`VIRTIO_INPUT_UML_NOTICE_REGISTRATION`) on the status queue when registering
or unregistering (details in `virtio_input_uml.h`). A kernel without the driver
change never answers a plug; the host drops held events after a bound.

Edit the canonical header, then run `sync-protocol.py --kernel-source PATH` to
copy it to `drivers/virtio/virtio_input_uml.h` in each line's kernel checkout
and amend the owning commit on each branch; `--verify` is the ordinary check
and also refuses a kernel whose `input-event-codes.h` already defines the
header's event type.
