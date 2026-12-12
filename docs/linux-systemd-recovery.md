# Disposable systemd installation and TUN recovery tests

The wrapper runs QEMU/KVM as an ordinary user with `-nic none`, a temporary
qcow2 overlay and a read-only NoCloud ISO. No TAP, bridge, host port forwarding
or shared host filesystem is configured. The installer, systemd operations,
signals and all network changes run inside the guest. The wrapper never invokes
sudo or falls back to the host if isolation fails.

## Run locally

Use an x86-64 Linux host with KVM access, `qemu-system-x86_64`, `qemu-img`,
`genisoimage`, Python 3 and the project build tools. From the repository root,
prepare a verified Debian 13 genericcloud amd64 image and static Linux binaries.
The example downloads the image and its SHA-512 checksum from the
[Debian cloud archive](https://cloud.debian.org/images/cloud/trixie/).
Verify a signed checksum file as well when available.

```sh
set -eu
work=$(mktemp -d)
image=debian-13-genericcloud-amd64.qcow2
url=https://cloud.debian.org/images/cloud/trixie/latest
(
  cd "$work"
  curl -fsSLO "$url/SHA512SUMS"
  curl -fsSLO "$url/$image"
  grep -F "  $image" SHA512SUMS | sha512sum --check -
)
CGO_ENABLED=0 make core daemon
make xray
python3 scripts/test-linux-systemd-vm.py \
  --image "$work/$image" \
  --core bin/sing-box --daemon bin/velumd --xray bin/xray \
  --log "$work/velum-systemd.log"
```

The wrapper uses the supplied image as the backing file without modifying it.
It removes the overlay and ISO on exit. The caller keeps the image, checksum
file and serial log in `$work`. If Xray is unavailable, omit `make xray` and
`--xray bin/xray`. That run switches between two VLESS Vision endpoints and
reports `"xray": false`.

## What runs inside the guest

The fixture requires QEMU/KVM virtualization, an explicit disposable marker
and loopback as the sole initial interface. It creates a dummy uplink, foreign
IPv4/IPv6 rules and routes, and a private token for a new unprivileged user.
The read-only ISO contains the repository layout with the installer scripts,
Python module, Polkit policy, control helper and supplied binaries. All files
are root-owned on the ISO. Executable files retain their execute bits.

The guest runs the production installer, which generates the service unit,
installs the binaries and starts the daemon. The tests check the following
properties.

- The service starts enabled and disconnected, accepts the GUI token and
  reports systemd mode with TUN allowed. Installed paths have the expected
  permissions. The private system token matches the GUI token.
- A real TUN opens on connect. A reconnect recreates the interface with the
  same active profile. A second connect while running changes the active
  profile and endpoint. With Xray supplied, the second profile uses XHTTP
  Reality and the API reports `sing-box+xray`. Disconnect restores the original
  IPv4/IPv6 routes and policy rules.
- Restart through the installed control helper and reinstall through the
  installed `install-service.sh` each begin with an active TUN. Each produces
  a new systemd invocation with a disconnected daemon and clean network.
  Reinstall preserves the interface setting, unit and manifest without
  passing `--bin-dir`.
- Normal stop preserves the private runtime directory. A source-bound route
  lookup for UID 1000 cannot use the root-only direct path. Foreign IPv4/IPv6
  rules at the same priority and routes in the same table survive stop.
- SIGSTOP followed by SIGKILL of the whole cgroup prevents Go cleanup.
  A temporary override disables restart so that `ExecStopPost` must clean up
  without help from a replacement daemon. A second crash checks the default
  automatic restart and a fresh connection.
- Suppressing `ExecStopPost` for one crash leaves a recovery journal and stale
  rules. Corrupting the journal must block startup, reinstall and uninstall
  while preserving the original files and network state. After repair, a
  second `ExecStartPre` command checks that the production hook removes the
  journal before the main process can attempt recovery.
- Repeated connect/disconnect cycles restore the network after recovery.
  The installed uninstaller stops an active tunnel and removes the managed
  files and enable link while preserving the unprivileged user's token.

Between independent scenarios the fixture runs `systemctl reset-failed` for
`velum.service` before a manual start. This avoids accumulating unrelated
starts against systemd's rate limit. The limit stays enabled, and the fixture
leaves the automatic restart after SIGKILL entirely to systemd.

The wrapper requires one successful result marker and a zero guest exit code.
A missing marker, timeout, failed assertion or denied KVM access fails the test.
Serial getty is masked only in the guest so it cannot interrupt the serial
test output. Network wait-online can time out during boot because the VM has
no external interface.

These checks cover the authenticated daemon API, local process lifecycle and
kernel network state. The example endpoints have no remote VPN servers.
For actual traffic through local test servers use `make test-network` in its
separate network namespaces. This VM also leaves GUI interaction, interactive
Polkit authorization, desktop DNS and other operating systems untested.

## Verification record

The tested `debian-13-genericcloud-amd64.qcow2` matched Debian's SHA-512 entry.

```text
5edd7292735159fc16780bd3a4316e35a3efd1cfd0bf4f8696ebb59142c764d793a4b274bbae704c7cf63b8de8dc8bff03ac8ec2c4f6e1d5e7bd0d13607afb9b
```

On 2026-12-12, both runs passed all 14 scenarios on Debian 13.8 with
systemd 257.13-1~deb13u1 and kernel 6.12.121+deb13-cloud-amd64. One run used
Xray 26.10.31 and switched from Vision to XHTTP. The other omitted Xray and
switched between Vision endpoints. Each serial log contained one successful
result and `GUEST_EXIT:0`. The base image checksum still matched after both runs.
