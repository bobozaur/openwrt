# Archer AX50 v1

## Build

Use the `ax50-integration` branch and its committed `feeds.conf.default` for the
full feature image. The default feed file pins matching public packages, LuCI
and routing revisions. An existing local `feeds.conf` overrides that file;
retain any local work separately and use the committed inputs for this build.

Start with a fresh clone and the ordinary
[OpenWrt build prerequisites](https://openwrt.org/docs/guide-developer/toolchain/install-buildsystem).
No private firmware cache, source override, image overlay or setup wrapper is
required.

```sh
git clone --branch ax50-integration https://github.com/bobozaur/openwrt.git
cd openwrt
./scripts/feeds update -a
./scripts/feeds install -a
cp config/ax50-full.config .config
make defconfig
make download -j8
make -j8
```

The committed seed selects **Lantiq**, **GRX500**, and **TP-Link Archer AX50 v1
(full services)**. It also preserves patented media functionality while
leaving the optional FFmpeg x264 encoder disabled. Selecting the profile alone
in `menuconfig` sets its package list; the seed supplies these additional
build choices. Use ordinary `make menuconfig` to adjust the selection if needed.

The full profile includes LuCI with native wireless setup, WireGuard, OpenVPN,
strongSwan/IPsec, PPP variants, multi-WAN and policy routing, DDNS, UPnP,
multicast helpers, SQM, storage, Samba, DLNA and related UI packages. Selecting
software does not configure or enable every optional service. The ordinary
device profile remains available for a smaller image, and package selection
can be changed in `menuconfig`.

Production selection leaves kernel profiling and tracing disabled. The build
enforces both kernel-bank bounds and the smaller rootfs-bank bound; a successful
package build alone does not prove the complete image fits. Output is under
`bin/targets/lantiq/grx500/`.

When moving from an older checkout that built multiple profiles in one
tree, save the images you need and run `make clean` before rebuilding.
Older builds could reuse external kernel modules across incompatible
kernel configurations. To check a profile switch, compare `ovpn.ko` in
the resulting image with a clean build of the same profile at the same
revision. Matching kernel release strings alone cannot detect this error.

## Forwarding and VPN acceleration

The Ethernet driver uses threaded NAPI, and new installations default to
packet steering across CPUs. Existing steering and firewall settings survive
an upgrade. With hardware flow offloading selected in the firewall, the
GRX500 Packet Acceleration Engine (PAE) can handle eligible wired TCP/UDP
lookups, NAT, TTL and checksum updates. Linux still handles egress, including
bridge forwarding decisions. The driver falls back to software for unsupported
rules, hash collisions and exhausted hardware resources. Its 4,096 hash slots
share 120 resource entries, with further limits on MAC addresses and MTUs.

Linux CPU 0 and CPU 1 run on physical VPE 0 and VPE 2, one per core.
Use Linux CPU numbers for affinity and packet steering. The other hardware
threads are outside the port's boot and interrupt configuration.

For services running on the router, `network.@globals[0].steering_flows`
also enables Receive Flow Steering (RFS) when packet steering is on. The
default is zero. A value of `128` requests 128 socket entries and 128 entries
per receive queue. Linux rounds each table up to a power of two. The script
preserves an existing nonzero `net.core.rps_sock_flow_entries` setting and
avoids resetting unchanged tables on reload. Check the socket count and
`/sys/class/net/wan/queues/rx-*/rps_flow_cnt` together. This option follows
local socket activity; it does not accelerate forwarded traffic or encryption.

Measure a forwarded connection between two external hosts. Compare
`ethtool -S wan | grep pae_` before and during a sustained transfer.
`pae_add_accepted` counts admissions, `pae_active_sessions` counts live
entries and `pae_return_packets` shows actual traffic returning from the
engine. Check `pae_capacity_fallbacks`, `pae_stale_returns` and
`pae_table_failures` alongside throughput, latency under load and CPU use.
Test both directions and check shaping, accounting and policy routing before
keeping offload enabled. Keep the same policy and endpoints for comparisons.
Compare short transfers as well as long ones. With flowtable counters enabled,
the driver reports completed returns at each poll and when removing a rule.
Packets still in flight at the last sample, device unbinds and connections
already removed from conntrack can leave gaps in traffic accounting.

WAVE600 uses the Linux wireless data path. Its vendor fastpath requires a
separate DirectConnect integration. The current driver rejects nonzero
`fastpath` and `rcvry_on` module parameters at probe; changing those options
prevents radio initialization. Keep `dual_pci=0` as well. This profile gives
one PCIe endpoint ownership of DMA and keeps the auxiliary link disabled.

VPN processing has separate requirements:

* WireGuard uses the kernel's ChaCha20 and Poly1305 library implementations.
  The full image builds the MIPS optimizations for both.
* OpenVPN includes kernel data channel offload (DCO). **Keep DCO disabled
  on an in-service AX50.** In LuCI, select **Disable Data Channel Offloading
  (DCO) support** under Topology. The equivalent setting in an OpenVPN
  interface in `/etc/config/network` is `option disable_dco '1'`. A standalone
  OpenVPN configuration uses `disable-dco`. Compatible profiles can otherwise
  select DCO automatically. DCO moves packet processing into the kernel;
  encryption can still run on the CPU.
* IPsec ESP and OpenVPN DCO can select kernel Crypto API implementations.
  `/proc/crypto` lists registered algorithms and drivers. Registration by
  itself does not establish which driver handled a connection.

An AX50 running the full profile at `36b38d012a` rebooted unexpectedly
during an isolated OpenVPN DCO test. The installed image contained an
`ovpn.ko` built for the EIP97 RAM profile. It accessed `sk_buff.data` at offset
164 while the kernel used 168. This mismatch could explain the reboot.
No serial trace or persistent crash log establishes the cause. The image
excluded EIP97, and OpenVPN with DCO disabled completed an AES-256-GCM
connection. Qualify a rebuilt image on a spare board with serial logging
and a recovery path before enabling DCO in service. Verify tunnel setup,
two-way traffic, rekey and teardown with software encryption first,
independently of any EIP97 testing.

For a short rekey test on the isolated board, pair a DCO server with a
userspace client. Set `reneg-sec 16 16` and `tran-window 10` on both
test peers and send traffic in both directions for at least 50 seconds.
At verbosity 6, check that the server swaps keys before the client retires
the previous key in each of the first two transitions. Check packet loss
and key synchronization errors. Repeat with the normal service timers.

### Experimental EIP97 support

The full and recovery profiles leave the GRX500 SafeXcel driver out. The
separate `config/ax50-eip97.config` seed builds a RAM-only qualification
image with `kmod-crypto-hw-eip97-grx500`, full kernel crypto self-tests,
OpenVPN DCO, IPv4/IPv6 IPsec and `ip-full`. Selecting SquashFS makes this
module unavailable, including for combined RAM and flash builds. The module
has no autoload entry and requires no EIP197 firmware.

Use the pinned packages feed. Its `ovpn-backports` keeps asynchronous
Crypto API callbacks on GRX500. The earlier EIP197 restriction also excluded
EIP97 from OpenVPN even when the kernel registered the driver. Other
SafeXcel platforms retain their existing restriction.

**Hardware validation is pending.**
Use a spare AX50 v1 with local serial access and a recovery plan. A DMA or
interrupt fault can hang a request or require a power cycle.

The driver offers `gcm(aes)` and `rfc4106(gcm(aes))`. It uses the two wired
EIP202 rings and 32-bit addresses. Registers, descriptors and tokens use
native big-endian words; the DMA engine swaps packet bytes within each
word. For example, a one-byte segment with both segment flags and five
token words gives `0x05c00001` on MIPS. The driver checks for the echoed
command ID before consuming a result. A private buffer isolates unaligned
packet data from other users of the same cache lines. Copying and queuing
cost CPU time. Requests with empty input, no output payload, more than one
page of input or output, or an unavailable DMA buffer go to software.

After preparing the feeds as above, save any other build output, then run:

```sh
cp config/ax50-eip97.config .config
make defconfig
make -j8
```

Follow only the serial RAM boot steps below, stopping after `bootm`.
**Do not install or flash the test image.** Keep a disconnected test LAN
and collect a software baseline before loading the module. Then run:

```sh
modprobe crypto_safexcel
dmesg | grep -Ei 'safexcel|eip97|alg:'
grep -A6 '^driver .*: safexcel-' /proc/crypto
grep '1e100000.crypto' /proc/interrupts
```

Wait for `selftest : passed` on both `safexcel-gcm-aes` and
`safexcel-rfc4106-gcm-aes`. Check both ring IRQs. If debugfs is mounted at
`/sys/kernel/debug`, sample these 32-bit counters after the tests and again
after each run:

```sh
for f in /sys/kernel/debug/grx500-eip97/ring*/*; do
    printf '%s: ' "$f"
    cat "$f"
done
```

`gcm_ok` and `rfc4106_ok` count successful hardware completions.
`fallbacks` counts software submissions. `auth_failures` can increase
during negative self-tests. Check `errors` and the kernel log for DMA,
timeout or length failures. Do not start a tunnel if the tests fail,
remain unknown, or produce no hardware completions.

Recreate one tunnel at a time after loading the module. Existing sessions
can keep their software transforms. Confirm DCO or ESP and AES-GCM
negotiation, then check that `gcm_ok` increases for OpenVPN or `rfc4106_ok`
increases for ESP while carrying traffic in isolation. Compare short and
MTU-sized packets in both directions. Use the same peer, cipher, shaping
and routing policy for each comparison. Record
throughput, CPU per core, latency and loss. Verify rekey, bad-tag rejection,
simultaneous traffic, repeated load/unload with idle tunnels removed, and
recovery from a stalled ring before considering production use. WireGuard
continues to use ChaCha20/Poly1305.

## Firmware and first use

The `wave600-firmware` package downloads and verifies the pinned vendor archives
during the build. The resulting image already contains the complete original
radio firmware cohort. It can initialize the radios without Internet access,
an existing firmware volume or a manual importer. Per-device calibration is
read from the protected OEM partition. See the
[firmware package documentation](../../../../package/firmware/wave600-firmware/README.md)
for sources, verification, migration and the unresolved firmware permission
boundary. This source publication does not grant redistribution rights for
vendor firmware or authorize publication of binary build output.

First boot uses ordinary OpenWrt defaults: LAN management and an Ethernet WAN,
with wireless disabled until configured. Set an administrator password and
configure the regulatory country, networks and wireless roles through LuCI.
The image does not contain a saved SSID, wireless key, uplink, country, VLAN or
preferred interface name. Native AP, station, supported concurrency, WDS,
bridges and VLANs use the normal OpenWrt controls. A wireless uplink can be
configured without first obtaining firmware through that uplink.

## Installation and upgrades

The build produces the standard AX50 `sysupgrade.bin`. Normal OpenWrt upgrades
write the inactive kernel/rootfs bank and restore saved configuration to that
bank's overlay. The confirmed bank remains the recovery path until the new
boot is confirmed. Use LuCI's firmware upgrade page or ordinary `sysupgrade`;
do not use a generic raw-flash operation.

Initial installation uses the OEM U-Boot serial console and a native OpenWrt
embedded-initramfs image. The
[AX50 hardware page](https://openwrt.org/inbox/toh/tp-link/archer_ax50)
documents the serial header and 115200 8N1 console; it does not provide an
installation method for this port. OEM web recovery has not been established
as a way to load these OpenWrt images.

Save the full `.config` and copy the full `sysupgrade.bin` outside the build
output directory before rebuilding. Move the saved configuration aside so
`.config` is absent when starting ordinary `make menuconfig`. From that fresh
selection, choose **Lantiq**, **GRX500**, the smaller **TP-Link Archer AX50 v1**
device profile, and an embedded ramdisk under **Target Images**
(`CONFIG_TARGET_ROOTFS_INITRAMFS=y`,
`CONFIG_TARGET_ROOTFS_INITRAMFS_SEPARATE=n`). Switching profiles in the full
configuration retains explicit package selections and does not produce the
smaller recovery image. Build the freshly selected profile's
`openwrt-lantiq-grx500-tplink_archer-ax50-v1-initramfs-uImage`. Both compressed
and expanded size bounds are enforced; the full services profile is not a
recovery ramdisk. Use a 3.3 V TTL UART with TX/RX/GND and no VCC connection.
Interrupt the OEM autoboot countdown with Space. At the tested U-Boot prompt:

```text
loady 82000000
```

Send the initramfs uImage with the terminal's YMODEM transfer, then boot the
received RAM image:

```text
bootm 82000000
```

These commands load RAM and boot its uImage; they do not save the bootloader
environment or invoke vendor flash-update macros. In the resulting native
OpenWrt environment, transfer the full sysupgrade image to
`/tmp/openwrt-ax50-sysupgrade.bin` using normal OpenWrt file transfer. From its
console, validate and install through the platform owner:

```sh
sysupgrade -T /tmp/openwrt-ax50-sysupgrade.bin
sysupgrade -n /tmp/openwrt-ax50-sysupgrade.bin
```

The initial installer accepts only its recorded OEM boot environment and
five-volume UBI layout. A rejected layout/environment requires a separate
compatibility assessment; no forced or generic raw flash operation is supplied.
For accepted input it preserves OEM fallback, calibration, identity data and
existing volumes, creates only the two standard OpenWrt overlays, and installs
the first OpenWrt bank. The serial RAM load/boot mechanism and the platform
installer have distinct qualification scopes; an image without embedded
initramfs support is not an initial-install image.

Factory reset clears the selected OpenWrt overlay and user configuration;
packaged radio firmware stays in the read-only image. The former importer's
shared firmware volume is retained without mounting or modifying it. Firmware
and driver versions stay paired through ordinary complete-image upgrades.
