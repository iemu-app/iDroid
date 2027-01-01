# Darwin UML host runtime

The arm64 Apple host that boots User-Mode Linux kernels: platform
capabilities, guest address spaces, CPU engines, devices, and the products that
compose them. [`../docs/architecture.md`](../docs/architecture.md) owns the
dependency direction and cross-module runtime contracts.

## Ownership

```text
api/       installed C API and ABI identity
include/   host copies of the host/Linux bridge and host-only guest contracts
platform/  Apple capabilities, VM, files, signals, sockets, camera, and
           hardware video encoder and decoder
memory/    guest address spaces, software MMU, and TLBs
cpu/       gadgets, JIT, executable memory, shared decode, and neutral
           engine selection
runtime/   guest-entry composition
device/    block, console, GPU, input, audio, video, camera, vsock, GNSS, and
           network providers, and the shared vhost-user transport
emulator/  options and product composition
app/macos/ standalone process adapter
app/initramfs/ host tool that writes a guest's per-run initramfs
```

Targets and source lists belong to these directories; `CMakeLists.txt` here
only composes them. Subsystem contracts live in the nearest README:
[platform](platform/README.md), the CPU engines
([arm64 gadgets](cpu/arm64/gadgets/README.md),
[arm64 JIT](cpu/arm64/jit/README.md),
[AArch32](cpu/arm64/aarch32/README.md),
[x86_64 gadgets](cpu/x86_64/gadgets/README.md),
[x86_64 JIT](cpu/x86_64/jit/README.md)), and the devices
([audio](device/audio/README.md), [audio codecs](device/audio_codec/README.md),
[block](device/block/README.md), [video](device/video/README.md),
[camera](device/camera/README.md), [vsock](device/vsock/README.md),
[GNSS](device/gnss/README.md)).

## Products and defaults

The standalone macOS application supports the arm64-userspace Linux kernel, the
separate x86_64-userspace kernel (`cmake --preset macos-x86_64`, defaulting to
`cgroup.memory=nokmem`), and the Android composition, all with 4 KiB guest
pages. Launcher `mem=` and `ncpus=` defaults live in `app/macos` (`ncpus=`
follows the [applications' vCPU limit](../docs/architecture.md#memory-and-executable-code));
explicit kernel arguments override them. The same x86_64 slice is the iOS
device and Simulator `KRuntime_X86_64_6_18_4K` runtime, which runs the gadget
engine and, on the device alone, the x86-64 JIT
([Kernarium](../Kernarium/README.md#runtimes-and-runs)).

Each macOS executable embeds an `Info.plist` (`app/macos/Info.plist.in`) naming
its bundle identifier for the [Metal shader cache](../docs/graphics.md#metal-shader-cache).
Privacy permissions use code-signing identifier `uml-darwin` (attributed to the
launching app/terminal) unless re-signed with `codesign` to bind the bundle
identifier.

The emulator library chooses no guest init or network. Linux products embed the
boot base archive and build a per-run initramfs unless `init=` or `initrd=` is
passed ([boot ramdisk contract](../tools/rootfs/boot-ramdisk/README.md)). The
Android macOS composition consumes an Android kernel artifact, takes a rootfs
directory and one directly writable GPT image, and never discovers Linux
desktop images. Kernarium's iOS frameworks and defaults live in
[`../Kernarium/README.md`](../Kernarium/README.md).

## Host-private boot parameters

A kernel argument `hostpriv.NAME=VALUE` (`hostpriv.NAME` means the value 1)
is a setting for the kernel's own drivers that the guest must not see: the
kernel takes it off before it assembles its command line
(`arch/um/kernel/host_params.c`), so `/proc/cmdline`, the boot log, bootconfig
and init's arguments and environment never carry it, and a driver reads it
with `um_host_param("NAME")` (`asm/host_params.h`); the last value given for a
name wins. `--root=off|on|safe` is KernelSU's switch: `on` passes
`hostpriv.ksu=1`, which starts KernelSU in a kernel built with it (the Android
product's root variant), `safe` passes `hostpriv.ksu=safe`, which starts it in
its safe mode with modules disabled, and `off`, the default, passes nothing,
which leaves the driver inert.

## Runtime, memory, and kernel loading

Owned by [`../docs/architecture.md`](../docs/architecture.md):
[runtime ownership](../docs/architecture.md#runtime-ownership),
[memory and executable code](../docs/architecture.md#memory-and-executable-code),
and [CPU execution and scheduling](../docs/architecture.md#cpu-execution-and-scheduling).

## CPU engines

Engine selection, executable-memory ownership, JIT slow-path boundaries and the
x86_64 profile are in [architecture](../docs/architecture.md#cpu-execution-and-scheduling);
lowering contracts are in each engine's README. Shared cache contracts:

- **Gadget cache and sharing.** Slots index per-address-space arenas tagged by
  resident space ID (`cpu/gadget_cache_geometry.hpp`; uncompactable keys run
  once uncached). Executors share bodies and links per address space unless
  `DARWIN_UML_GADGET_SHARED_BODIES=0` (`cpu/gadget_shared_space.hpp`).
- **Bounded growth.** Shared spaces renew when mostly freed, destroyed spaces
  release on next entry, and `cpu/gadget_cache_budget.hpp` enforces a
  process-wide byte budget (`--gadget-cache-budget=`, also the gadget-cache
  term of the GPU budget in
  [architecture](../docs/architecture.md#memory-and-executable-code)) by
  shedding idle/least-active spaces with shed storage freed once the last
  holder lets go.
- **Code writes.** Cross-vCPU and cross-process code synchronization follows
  [architecture](../docs/architecture.md#translation-caches-and-guest-debugging)
  (and `flush_dcache_folio()` for x86_64 page-cache writes).
  `DARWIN_UML_CODE_HOLDER_COUNTERS=<path>` logs holder counters;
  `UML_GADGET_EXECUTION_HISTOGRAM` is a default-off instruction-mix diagnostic
  build.
- **JIT.** Per-executor caches derive from one process budget
  (`cpu/arm64/jit/jit_cache_geometry.hpp`) with address-space-scoped links in
  private writable data; semantic slow-path atomic/exclusive/ordered accesses
  are single-copy atomic host accesses.

## Devices

The vhost-user transport and graphics stack live in
[architecture](../docs/architecture.md#devices-and-graphics) and
[`../docs/graphics.md`](../docs/graphics.md) (the host Venus route fails closed
on invalid memory/range/ownership/ack/reconnect state). Kernarium's attached
devices and display geometry live in
[`../Kernarium/README.md`](../Kernarium/README.md#devices-and-display).

### User network

The SLiRP provider (`device/network/slirp/`) owns the user network using the
maintained libslirp series ([`../dependencies/README.md`](../dependencies/README.md)).
The macOS launcher's `--no-network` disables the host network provider and
leaves the guest's `eth0` without carrier or a default route.

- **Forwards and link:** host forwards survive provider reopen without removing
  the guest NIC, filesystem socket paths clean up on exit, guest MAC is
  configurable (`--net-mac`, `uml_slirp_net_set_mac`) and reflected in
  ARP/DHCP/DNS, and transmits into a full ring wait briefly (`provider.hpp`).
  Android app forwards are reconciled by the SLiRP worker and gated by the
  guest lifecycle. Closing the gate for a pause keeps accepted TCP flows.
  The macOS Android launcher can submit a loopback TCP forward after boot
  with `--app-net-forward`.
- **DNS and path changes:** the provider answers guest DNS via the host system
  resolver with SLiRP's DNS proxy off (avoiding Local Network prompts for
  router queries; negative lookups return `SERVFAIL` while the host has no
  network path). Guest TCP connections bound to lost host interface addresses
  are reset after a stability hold (`slirp/address_reset.hpp`).
- **Counters and multicast:** DNS, DHCP and TCP outcomes are counted as numbers
  only—never addresses, ports or names—for the session record
  (`slirp/network_counters.hpp`). Guest IPv4 multicast is dropped; Local
  Network permission is triggered only when the guest reaches the local network.
- **Host isolation:** the guest cannot reach the host machine
  (`disable_host_loopback` plus refusal of TCP, UDP and ICMP to any host
  interface address, broadcast or `127.0.0.1`, failing closed if the host
  address table goes stale; `slirp/host_addresses.hpp`). Only SLiRP's own
  gateway/DNS/DHCP services and explicit host forwards cross the boundary;
  guest forwards to Unix sockets exist only in the unpackaged test build
  (`UML_TEST_SLIRP_GUEST_FORWARD`).

### Network modes

`--network-mode=null|host|tproxy` (the kernel's `darwin_net.mode=`, which the
guest reads back from `/sys/module/darwin_net/parameters/mode`) states how the
guest reaches the network; a run that states none has the user network, with
host sockets beside it when `--host-sockets` asks. `--host-network` is host
mode. `--host-sockets=loopback|network` sets the reach of a listener on a
wildcard address in host and tproxy modes and is ignored in null mode. The
macOS Android launcher passes a stated mode on to Android as
`androidboot.kernarium.net_mode`.

- null: the guest has loopback alone.
- host: the guest's sockets are host sockets and its interfaces mirror the
  host's ([host network](#host-network)); no frame leaves the guest, so a tun
  or WireGuard device cannot be created.
- tproxy: the guest's own stack routes, filters and sends through `hostnet0`,
  behind which the kernel carries each flow on a host socket
  ([proxy](#proxy)).

### Host sockets

With host sockets (host mode, or `--host-sockets` in a run that states no mode,
the kernel's `darwin_hostsock_kern.enable=1`), a
userspace TCP, UDP or ping socket of the guest's initial network namespace
carries its data on a non-blocking Darwin socket that `network/host_sockets`
owns, so a
guest service listening on a port is reachable at that port on the host, and
the guest reaches the host's loopback services at 127.0.0.1. The bridge entries
are `darwin_uml_hsock_*` (`kernel/common/abi/darwin_uml_network.h`); every value
crossing them is neutral, and every result is a Linux errno.

- The guest's own socket stays the shadow: LSM labels, the cgroup programs that
  admit a socket, credentials, mark, cookie and every `SOL_SOCKET` option live
  there. The guest's firewall sees the traffic through packets that stand for
  it: a connection's first packet, or a datagram to or from a new peer,
  passes routing and the netfilter hooks a local packet passes, and every send
  and receive passes the socket's cgroup skb programs; a drop fails the call
  with `EPERM`. Matches on later packets (counts, lengths, flags) and NAT see
  nothing: the stand-ins are untracked, so conntrack and NAT leave them alone
  and a conntrack state match (`ct state`, `-m conntrack`) sees `UNTRACKED`.
  A connection or datagram the guest has no route for passes only the cgroup
  programs. `darwin_hostsock_kern.filter=0` turns the stand-ins off.
- A socket that, before it has connected, listened or moved data, addresses
  the user network (10.0.2.0/24, in a run that has one), a link-local,
  multicast or broadcast address, binds a privileged UDP port, binds a device
  or joins a group stays on the guest stack, so DHCP and the name server at
  10.0.2.3 behave as on Linux. A socket that is only bound can still move; the
  guest's socket then takes the bound address. The SLiRP user network stays
  attached for them unless the run mirrors the host network.
- A UDP connect to port 0, Linux's route check, succeeds through the host's
  routes (Darwin refuses port 0, so the host connects to a stand-in port), so
  the guest sees the host's IPv4 and IPv6 reachability. What such a socket
  sends without an address is dropped.
- A ping socket is an unprivileged Darwin ICMP or ICMPv6 datagram socket whose
  port is its echo identifier. Darwin hands every ICMP socket every message,
  so the host writes the identifier into each request, demultiplexes replies
  and errors, and queues a socket's errors when it set `IP_RECVERR` or
  `IPV6_RECVERR`; `MSG_ERRQUEUE` reads them as Linux's ping sockets do, which
  is what ping's "time to live exceeded" and an ICMP traceroute read. UDP
  sockets have no error queue.
- A listener bound to 0.0.0.0 or :: listens on the host's 127.0.0.1 and ::1
  in its stead, so the network's connections are refused at the handshake
  (Darwin's bound-interface options do not filter arriving IPv4); the guest
  still sees the wildcard it bound. `--host-sockets=network` listens on the
  wildcard itself.
- With a name server, a socket connected or sending to its port 53 is
  answered by the host's resolver (the one the user network uses) over a Unix
  socket pair, and a TCP connection to any other of its ports is refused, so
  the guest's DNS never leaves the host.
- Readiness is one-shot: an operation that would wait arms the host socket's
  direction, and the host reports events through one descriptor whose
  interrupt wakes the sockets it names. `network-host-sockets` checks the host
  side.

### Host network

In host and tproxy modes the run has no user network, and its host sockets
answer DNS on 10.255.255.254. `network/host_network` takes snapshots of the
host's interfaces and addresses (getifaddrs), its routing table (the routing
socket's `NET_RT_DUMP` sysctl; where the system refuses it, the subnets of the
addresses and a default route through the path's gateway stand in) and of the
system's path (Network.framework), when the path changes and every 30
seconds; the bridge entries are `darwin_uml_hnet_*`. `network-host-network`
checks the host side.

In host mode the kernel shows each host interface as a `hostmirror` device
(`ip link add NAME type hostmirror host IFNAME|primary [fakedhcp on]`, or
`/sys/class/net/NAME/host` and `fakedhcp`). At boot, and when one appears,
every interface that is up, is not loopback and has an address beyond
link-local gets one under its own name, except `ipsec*` names and, while a
`primary` mirror exists, the interface that is primary. A mirror
follows its interface by host index, so the guest may rename or delete it; a
`primary` mirror follows the system's path, and its carrier drops for two
seconds when the path moves. A mirror's addresses and routes are the host's,
and a request that would change them (an address, a route, `disable_ipv6`)
succeeds and changes nothing. With `fakedhcp` a mirror is an ordinary device
instead, which answers DHCP with the interface's IPv4 address (192.0.0.2/29
when it has none), a router on its subnet, the name
server and an infinite lease, and ARP for every address but the guest's own;
its carrier drops when that lease changes. Mirrors send nothing.

### Proxy

In tproxy mode the kernel registers `hostnet0` (kind `hostnet`), which
answers DHCP as a `fakedhcp` mirror of the primary does, and router
solicitations with the primary's IPv6 prefixes, not on link. What it
transmits enters a network namespace of the kernel's own, whose transparent
proxy terminates each TCP connection once the host's connect succeeds (a
refused connect resets the guest's, an unreachable destination answers with
ICMP) and carries each UDP flow and ping on a host socket; replies enter
through `hostnet0`, so the guest's own routing, firewall, tun devices and
WireGuard apply. Nothing outside reaches a guest listener but a port forward
(below). Other IP protocols, multicast and broadcast do not leave the guest,
and the host's own services are reachable only through the address of
another of its interfaces.

### Port forwards

`network/host_sockets/port_forwards` holds the forwards of a tproxy guest:
the iOS application's (runtime API 63), kept for the process and served while
a run uses tproxy mode, and the macOS launchers'
`--port-forward=PROTOCOLS:HOSTPORT:GUESTPORT` (PROTOCOLS `tcp`, `udp` or
`tcp+udp`, on the host's loopback, repeatable). Each forward that is on holds a
TCP listener and a UDP socket on its host port (the loopback address, or the
wildcard when it is open to other devices), and one thread waits in a kqueue
on them. macOS (not iOS) binds a port below 1024 on one address only for a
privileged process, so there a forward for this device alone on such a port
holds the wildcard and resets the connections, and drops the datagrams, of
peers off the loopback. An accepted connection, and each UDP peer's own datagram socket
pair (which ends after 90 seconds without traffic), enters the run's host
socket table and is queued with the forward's guest port
(`darwin_uml_hsock_inbound`, bridge ABI 31; its event comes as the socket
`DARWIN_UML_HSOCK_INBOUND_QUEUE`'s). The proxy takes each as a flow the other
way round: its transparent socket, bound to the peer's address (the router's
for a peer on the host's loopback or at the guest's own address), connects or
sends to the guest's port, so the packets pass the guest's PREROUTING (a DNAT
rule) and INPUT as the network's do, the listening socket sees the peer's
address and the guest's answers return on the same flow. The host and guest
ports may differ. In host mode a guest service listens on the host itself, so
the forwards are kept and not served. `network-port-forwards` checks the host
side.

### Guest sockets

A host component can open a TCP or UDP socket of the guest's own network
stack: `network/guest_sockets` queues the request (a Linux uid, the type and
a peer address) and the kernel (`CONFIG_UML_DARWIN_GUEST_SOCKETS`, the bridge
entries `darwin_uml_gsock_*`) creates the socket in the initial network
namespace under that uid's credentials, with no capabilities. The socket is a
file opened as that user, so its `sk_uid` and owner are the uid: the cgroup
programs that admit a socket, Android's uid eBPF programs, `-m owner` and
`meta skuid` rules, uid routing rules (a VPN's uid ranges), netfilter and
conntrack apply as to an application's socket, and in tproxy mode the packets
leave through `hostnet0` or a tun device as usual. It is a kernel socket to
SELinux, which checks nothing on it. The kernel connects without
blocking, reports the result, and relays bytes (or datagrams) between the
socket and a host descriptor: what the descriptor delivers is sent, what the
socket receives is written to it, and an end of stream on either side shuts
the other's sending side. Nothing in guest userspace takes part.

`kernarium_runtime_api.connect_guest_socket` (runtime API 66) returns one end
of a Unix socket pair (a stream for TCP, datagrams for UDP) connected through
such a socket, or a negated Darwin errno. The macOS launchers take
`--guest-socket-forward=HOSTPORT,UID,ADDRESS,PORT`, repeatable: each
connection to 127.0.0.1:HOSTPORT becomes a guest TCP connection of UID to
ADDRESS (an IPv4 or IPv6 literal) and PORT, for tests of per-user rules.
`network-guest-sockets` checks the host side.

### Host directories

`--host-directory=TAG=PATH` (or `--host-directory-read-only=TAG=PATH`) shares a
host directory that the guest mounts with `mount -t darwinfs TAG DIR`
(options `uid=`, `gid=`, `file_mode=`, `dir_mode=`, `escape_names`,
`coherent`, `actimeo=`). Each
guest file is a host file under `files/host_directories`; the bridge entries
are `darwin_uml_hfs_*` (`kernel/common/abi/darwin_uml_files.h`), and
`files-host-directories` checks the host side.

- The guest's type, mode, owner and device number live in the host file's
  `com.kernarium.guest.stat` attribute, and each guest extended attribute
  (SELinux labels and POSIX ACLs among them) in a `com.kernarium.guest.x.`
  attribute, so the host sees plain files and directories, private to its
  user: a guest symbolic link is a file holding its target, and a device,
  FIFO or socket an empty file. A host file without guest metadata takes the
  mount's owner and modes.
- A path resolves beneath the share without following a host symbolic link,
  so the guest reaches nothing outside it. A path longer than Darwin's
  1024-byte path argument resolves a run of components at a time, so the
  guest's 4096-byte paths reach the host.
- APFS keeps only UTF-8 names, two names that differ only in Unicode
  normalization are one file, and on a case-insensitive volume, such as a
  Mac's startup volume, so are two that differ only in case. A mount shows
  the host's names as they are and refuses a name that is not UTF-8
  (`EILSEQ`), so a share the host's own applications also use looks the
  same from both sides, on either kind of volume. A share only the guest
  changes is mounted with `escape_names`, and every guest name then maps to
  exactly one host name and reads back as the guest's bytes (`host_form`).
  The share's volume, when the share is added, chooses how: on a
  case-sensitive volume, a guest name that is not UTF-8 has a host name in
  which each stray byte is U+F700 plus the byte (a character of its own in
  U+F780 to U+F7FF is escaped the same way), and any other name is its own
  host name; on any other volume, each ASCII capital letter and each byte
  from 0x80 up is U+F700 plus the byte, so no case or normalization
  mapping joins two host names. A folder is read back with the form that
  wrote it, so it stays on its kind of volume. Each escape is one UTF-16
  code unit, so the host name of a guest name, at most 255 bytes, stays
  within APFS's limit of 255 code units. Each mount has its own identifier
  and options.
- The guest kernel's host workers make every call that reaches the host's
  file system ([kernel README](../kernel/common/README.md)), so no vCPU waits
  on it; only reading and closing a directory's snapshot, which copy and free
  memory, run on a vCPU. `write()` gives the host its bytes before it
  returns, and mapped pages are written back.
- A share mounts in one of two modes; the page cache serves both, so mapped
  files and executables work in either. On a guest-owned share, a file of 256 KiB
  or more that is mapped only to be read is used in place instead, for as long as
  nobody has it open for writing
  ([`device/block`](device/block/README.md#files-of-the-data-folder-used-in-place)).
  - **Guest-owned** (no `coherent`), such as Android's /data: the share is
    the guest's alone while it is mounted, and the host must not change it
    then. The guest trusts every name it has looked up and every attribute
    it holds, and asks the host for a file's attributes again only once a
    change of its own has ended, since the host keeps its own times, sizes
    and allocation.
  - **Coherent** (`coherent`, with `actimeo=MS`, 1000 by default), such as
    the shared storage the Files app shows, which the host's own
    applications change too: NFS's close-to-open consistency. Opening a
    file asks the host for its attributes whatever their age, and a name
    that now names another host file, or none, is looked up again; closing
    a file writes its mapped pages back, and `write()` writes through. A
    host file stays the same file while its inode number, type and birth
    time do; macOS moves a birth time back to an earlier modification time
    it is given, and a file the guest gives one keeps its inode. A
    file has changed when its host identity, size, modification time or
    change time has: the guest's mapped writes reach the host first (those
    past an end the host cut are dropped, as a truncation drops them), then
    the cached pages of the older version go, and while one cannot go the
    file stays stale and the next access tries again. Names, absent ones
    included, and attributes older than MS are asked for again by a lookup,
    `stat`, `read`, `mmap`, `SEEK_END` and `readdir`, and an append goes at
    the host's end of the file; `actimeo=0` asks on every access.
  - A coherent mount also hears the host's changes as they happen, so MS is
    only a backstop: what the host reports changed (`darwin_uml_hfs_events`)
    expires that path's name, the names in its directory, its attributes
    and its cached pages at once. On macOS the host watches every share a
    coherent mount uses (FSEvents) and reports what other processes change;
    on iOS the application reports what file coordination tells it, through
    `uml_emulator_host_directory_changed()` (Andarium's
    `SharedStorageWatcher`, runtime API 66). The process's own writes, the
    guest's among them, are never reported.
  - Locks are the guest's own in both modes: the host's applications take
    none the guest sees, so a file both sides write at once, such as a
    database, is not supported. `fsync` is a host `fsync` in both.
- A file the guest has open holds a host descriptor until the guest lets
  its inode go, so mounting a share raises the process's descriptor ceiling
  as far as the host allows; an iOS application starts with a small one.

## Guest storage and lifecycle

Sync, quiesce, resume and the management console are owned by
[architecture](../docs/architecture.md#guest-lifecycle). An Android guest's
storage is the release's read-only system disk, whose GPT the runtime validates
against the release's layout without rewriting it, and the instance's data and
metadata folders ([`device/block`](device/block/README.md)); a folder has no
capacity of its own. An image boot's data disk grows at the application's
request ([`../Kernarium/README.md`](../Kernarium/README.md#lifecycle)).

## API and validation

The installed public C API lives under `api/include/uml/`, independent of the
host/kernel bridge under `../kernel/common/abi` (follow the ABI README for
changes). Use the workflows in [`../docs/testing.md`](../docs/testing.md);
`architecture-audit` checks source ownership, dependency direction,
executable-memory ownership, test registration and platform isolation.
