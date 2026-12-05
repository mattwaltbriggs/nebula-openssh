# nebula-openssh

Packages and prebuilt add-ons for the **Nebula pad** (Ingenic X2000 / XBurst2, MIPS32r2,
little-endian, soft-float, Linux 4.4.94, glibc 2.29 system):

| Package | Version | What it does |
| --- | --- | --- |
| `openssh-nebula` | 10.6p2-4 | OpenSSH 10.6p2 `sshd` server, plus `ssh`, `ssh-keygen`, `scp`, `sftp-server` |
| `nebula-mdns` | 1.3-1 | Announces `nebula.local` and its services over mDNS (Bonjour) at startup |
| `nebula-printerwatch` | 1.0-1 | Watches the 3D printer motherboard connection and primes the pad for printing when it powers back on |

Prebuilt add-ons (release archives, not opkg packages):

| Add-on | Version | What it does |
| --- | --- | --- |
| [Pillow](https://github.com/mattwaltbriggs/nebula-openssh/releases/tag/pillow-13.0.0) | 13.0.0 | Pillow for the pad's OctoEverywhere Python 3.14 venv, enabling images in notifications |
| [Shapely + GEOS](https://github.com/mattwaltbriggs/nebula-openssh/releases/tag/shapely-1.8.5) | 1.8.5 / 3.9.5 | Shapely and GEOS for the pad's Moonraker Python 3.8 venv, enabling G-code object processing (`EXCLUDE_OBJECT_DEFINE`) |

Install `openssh-nebula` first. `nebula-mdns` is optional, but it's what lets you use
`ssh -p 2222 root@nebula.local` and find the pad in Bonjour browsers.

## What's in the repo

| Path | Purpose |
| --- | --- |
| `release/*.ipk` | Installable opkg packages (also attached to the GitHub release) |
| `packages/openssh-nebula/` | Control files, `S41sshd` boot script, `sshd_config` |
| `packages/nebula-mdns/` | Control files and the `S42mdns` boot script |
| `packages/nebula-printerwatch/` | Control files, `S43printerwatch` boot script, watcher and prime config |
| `mdns/mdns-announce.c` | Source for the mDNS responder used by `nebula-mdns` |
| `build/build.sh` | Rebuilds everything from upstream source tarballs |
| `build/build-pillow.sh` | Cross-builds Pillow for OctoEverywhere |
| `build/build-shapely.sh` | Cross-builds GEOS and stages Shapely for Moonraker |
| `make-ipk.py` | Builds the `.ipk` files from `packages/` |

## Why it's built this way

The binaries are statically linked against musl (via Zig's cross compiler), so they don't
depend on the pad's glibc. OpenSSL is built without threads or assembly, and OpenSSH without
its syscall sandbox. Two device-specific findings drove these choices:

- The kernel rejects the seccomp sandbox (`prctl(PR_SET_SECCOMP): Invalid argument`).
- The hard-float musl build crashed `sshd-auth` after login, so the packages use soft-float.

The SSH package is configured with `--without-pam`, so there is no PAM and no keyboard-interactive
backend. `KbdInteractiveAuthentication no` is set in the default config; leaving it on causes
a crash after the password prompt.

## Install

### 1. Download the packages

Download the `.ipk` files from the
[latest release](https://github.com/mattwaltbriggs/nebula-openssh/releases/latest) and copy
them to the pad over sftp, e.g. to `/root/`.

### 2. Install openssh-nebula

If you copied `S41sshd` into `/etc/init.d` by hand earlier, remove it first, since the package
installs its own copy and opkg won't overwrite a file it doesn't own:

```sh
rm -f /etc/init.d/S41sshd
opkg install /root/openssh-nebula_10.6p2-4_mipsel-3.4.ipk
```

The postinst creates the `sshd` user (uid/gid 74), `/var/empty`, and an ed25519 host key in
`/etc/ssh/` if one isn't there already.

When upgrading, opkg asks before overwriting `/etc/ssh/sshd_config` and the init script,
since they are conffiles. Keep your version of `sshd_config`, and make sure it contains
`KbdInteractiveAuthentication no`.

### 3. Install nebula-mdns (optional)

```sh
rm -f /etc/init.d/S42mdns      # only if you copied one there by hand
opkg install /root/nebula-mdns_1.3-1_mipsel-3.4.ipk
```

### 3. Install nebula-printerwatch (optional, depends on the printer services)

```sh
opkg install /root/nebula-printerwatch_1.0-1_mipsel-3.4.ipk
```

### 4. Start the services

```sh
/etc/init.d/S41sshd start
/etc/init.d/S42mdns start
/etc/init.d/S43printerwatch start
```

Check the SSH listener with `grep ':08AE ' /proc/net/tcp` (port 2222 in hex; state `0A`
means listening).

Use the full path `/usr/sbin/sshd` if you run it by hand. On the Nebula, `/opt/sbin/sshd`
(Entware's OpenSSH) comes first on `PATH` and would run instead. The init script already uses
the full path.

### 5. Start at boot

The firmware's `/etc/init.d/rcS` runs every `S??*` script in `/etc/init.d` with `start` at
boot. Each script refuses to start a second copy if one is already running. `S42mdns` runs
after `S41sshd`, and `S43printerwatch` runs after `S42mdns`, so the SSH service is up before
the mDNS announcer, which is up before the printer watcher.

Manage a service with:

```sh
/etc/init.d/S41sshd start|stop|restart|status
/etc/init.d/S42mdns start|stop|restart|status
/etc/init.d/S43printerwatch start|stop|restart|status
```

Don't put these scripts in `/opt/etc/init.d`. Entware's `rc.unslung` isn't running on this
device, so those scripts don't run at boot anyway, and Entware's `S40sshd` starts its own sshd.

### 6. Connect

```sh
ssh -p 2222 root@nebula.local
```

or `ssh -p 2222 root@<pad-ip>` if mDNS isn't working on your network.

## Printer power-cycle watcher (nebula-printerwatch)

`nebula-printerwatch` watches the Moonraker-backed printer connection on the pad and, when the
printer comes back online after a power cycle of the Ender 3 V3 SE motherboard, fires the
configured prime action (a G-code command delivered through Moonraker's API).

This replaces the manual step of resetting the pad after switching the motherboard off and on.

The watcher polls Moonraker at `http://127.0.0.1:7125` (override with `MOONRAKER_URL`) every 5
seconds. It watches two endpoints:

- `GET /api/printer` — printer state flags (`error`, `closedOrError`, `operational`).
- `GET /server/info` — `klippy_connected` and `klippy_state` (`ready` == healthy).

It judges the printer unhealthy when Klippy is not `ready`, or when the printer flags report an
error/closed state.

While unhealthy, it sends `POST /printer/firmware_restart` to Moonraker, which clears the
Klipper shutdown state and resets the MCU (per Moonraker docs, a plain `RESTART` does not clear
the shutdown, `FIRMWARE_RESTART` does), and restarts the MJPG camera streamer so the camera
streams come back up.

When the printer transitions from unhealthy to healthy, it fires the prime action once via
`POST /printer/gcode/script` with `{"script": "<gcode>"}`.

The prime action lives in `/etc/printerwatch/prime.conf`:

```
gcode = G28
printer = printer
```

Change `gcode` to whatever priming/arming step you want (for example a prime line or homing
sequence), and `printer` to the Moonraker printer name if it isn't `printer`.

## nebula.local (mDNS / Bonjour)

`nebula-mdns` announces the host `nebula.local` and a list of services. The list is in
`/etc/nebula-mdns/services.conf` (a conffile, so your edits survive upgrades):

```
label|type|port|path
Nebula|_ssh._tcp|@SSH_PORT@|
Nebula|_sftp-ssh._tcp|@SSH_PORT@|
Nebula|_sftp._tcp|@SSH_PORT@|
Nebula Creality|_http._tcp|80|/
Nebula Fluidd|_http._tcp|4408|/
Nebula Mainsail|_http._tcp|4409|/
Nebula Camera|_http._tcp|8080|/?action=stream
Nebula Camera 2|_http._tcp|8081|/?action=stream
Nebula Moonraker|_http._tcp|7125|/server/info
```

`@SSH_PORT@` is replaced at startup with the `Port` setting from `/etc/ssh/sshd_config`, so
the SSH and SFTP entries follow your SSH config. The path is published as a TXT `path=`
record, which Bonjour browsers use to build the URL.

To add a service, add a line and restart: `/etc/init.d/S42mdns restart`.

On the Mac, the services show up in these browsers:

| Browse for | Shows |
| --- | --- |
| `_ssh._tcp` | SSH access, `ssh -p 2222 root@nebula.local` |
| `_sftp-ssh._tcp`, `_sftp._tcp` | SFTP over SSH |
| `_http._tcp` | The Creality, Fluidd, and Mainsail web UIs, both cameras, and Moonraker |

Test from the Mac with:

```sh
dns-sd -G v4 nebula.local                  # address
dns-sd -B _http._tcp local                 # browse for web UIs, cameras, Moonraker
dns-sd -L "Nebula Fluidd" _http._tcp local # host, port and path for one service
```

To run it by hand: `/usr/sbin/mdns-announce -c <config> [-n <host>.local] [-a <ipv4>] [-i <ipv4>]`.

## OctoEverywhere on the pad

The OctoEverywhere service runs from `/usr/data/octoeverywhere-env`. That venv has to match the
Python under `/usr/data/opt`, which is Python 3.14 on the current firmware. If the service dies at
startup with `ModuleNotFoundError`, rebuild the venv on the pad:

```sh
/usr/data/opt/bin/python3.14 -m pip install virtualenv
/usr/data/opt/bin/python3.14 -m virtualenv /usr/data/octoeverywhere-env.new
grep -v '^pillow' /usr/data/octoeverywhere/requirements.txt > /tmp/oe-req.txt
/usr/data/octoeverywhere-env.new/bin/pip install -r /tmp/oe-req.txt
mv /usr/data/octoeverywhere-env /usr/data/octoeverywhere-env.old
mv /usr/data/octoeverywhere-env.new /usr/data/octoeverywhere-env
/etc/init.d/S66octoeverywhere_service restart
```

`pillow` is filtered out of that list because PyPI has no MIPS wheel and it can't be compiled on
the pad. Install the cross-built copy described below after the venv is in place.

Check `/usr/data/printer_data/logs/octoeverywhere.log` for `Handshake complete`. Don't restart
repeatedly: OctoEverywhere rate-limits rapid reconnects.

### Pillow (images in notifications)

Pillow is needed for images in OctoEverywhere notifications. `build/build-pillow.sh` cross-builds
it for the pad from a Mac or Linux host using Zig, zlib and IJG libjpeg. The target is MIPS32r2
little-endian, soft-float, glibc 2.27 (the Entware runtime in `/usr/data/opt/lib`, not the 2.29
system libc) and CPython 3.14, matching the pad's interpreter.

The script needs `curl`, `tar` and `python3` on the host. It downloads Zig 0.17.1, the Entware
`python3-dev` headers, zlib, libjpeg and the Pillow source on first run:

```sh
build/build-pillow.sh
```

A prebuilt archive is attached to the [Pillow 13.0.0
release](https://github.com/mattwaltbriggs/nebula-openssh/releases/tag/pillow-13.0.0). If you only
need to install Pillow, use that instead of building it.

The staged result is `$HOME/nebula-pillow/out`, containing `PIL` and
`Pillow-13.0.0.dist-info` (override the work directory with `WORK=/path build/build-pillow.sh`).
Copy both into the venv, replacing any previous copy. Use one `rsync` per directory so `--delete`
only touches that directory:

```sh
rsync -a --delete -e 'ssh -p 2222' "$HOME/nebula-pillow/out/PIL/" \
  root@nebula.local:/usr/data/octoeverywhere-env/lib/python3.14/site-packages/PIL/
rsync -a --delete -e 'ssh -p 2222' \
  "$HOME/nebula-pillow/out/Pillow-13.0.0.dist-info/" \
  root@nebula.local:/usr/data/octoeverywhere-env/lib/python3.14/site-packages/Pillow-13.0.0.dist-info/
```

Then restart OctoEverywhere once and verify Pillow in the venv:

```sh
/usr/data/octoeverywhere-env/bin/python3 -c \
  'from PIL import Image; im = Image.new("RGB", (8, 8), "red"); print(im.size, im.mode)'
```

To install the prebuilt release instead, download the tarball, remove the old `PIL` and
`Pillow-13.0.0.dist-info` from site-packages, and extract the tarball there. Its top level is
`PIL/` and `Pillow-13.0.0.dist-info/`, so run `tar` from the site-packages directory (the release
notes have the exact commands and checksum).

The `dist-info` marks Pillow as installed so pip doesn't try to rebuild it when OctoEverywhere
updates its dependencies. To move to a new Pillow release, set `PILLOW_VER` when running the
script and copy the new directory name.

The pad's OctoEverywhere camera capture can't resolve `nebula.local` through mDNS, so point the
name at the loopback address on the pad only. LAN devices still use mDNS:

```sh
echo "127.0.0.1	nebula.local" >> /etc/hosts
```

## Moonraker object processing (Shapely + GEOS)

Moonraker can rewrite uploaded G-code with `EXCLUDE_OBJECT_DEFINE` entries so Fluidd,
Mainsail and Klipper can exclude individual objects. That feature imports Shapely, which is
not in the pad's Moonraker virtualenv and has no MIPS wheel on PyPI. Without it Moonraker logs
a Shapely warning and falls back to a simpler hull, or skips object processing.

Shapely itself is pure Python and loads GEOS through `ctypes`, so only GEOS has to be
compiled. `build/build-shapely.sh` cross-builds GEOS 3.9.5 and stages Shapely 1.8.5 with the
shared libraries in `shapely/.libs`.

This target is **not** the same as the OpenSSH packages. Moonraker runs on the pad's system
Python 3.8 (`/usr/data/moonraker/moonraker-env`), so the libraries target MIPS32r2
little-endian, hard-float FP64, nan2008 and glibc 2.29 (the system libc), not Entware's
soft-float glibc 2.27.

The script needs `curl`, `tar`, `python3`, `cmake` and an LLVM `llvm-strip`. `patchelf` is
installed into a temporary venv if it is not already on `PATH`:

```sh
build/build-shapely.sh
```

A prebuilt archive is attached to the [Shapely 1.8.5 + GEOS 3.9.5
release](https://github.com/mattwaltbriggs/nebula-openssh/releases/tag/shapely-1.8.5). If you
only need to install it, use that instead of building; the release notes have the download,
backup, extract, verify and rollback commands.

The build works in `~/nebula-shapely` by default (set `WORK=` to change that). The staged
result is `$HOME/nebula-shapely/out`, containing `shapely/` and `Shapely-1.8.5.dist-info/`.
Copy both into Moonraker's site-packages, replacing any previous copy. Use one `rsync` per
directory so `--delete` only touches that directory:

```sh
rsync -a --delete -e 'ssh -p 2222' "$HOME/nebula-shapely/out/shapely/" \
  root@nebula.local:/usr/data/moonraker/moonraker-env/lib/python3.8/site-packages/shapely/
rsync -a --delete -e 'ssh -p 2222' \
  "$HOME/nebula-shapely/out/Shapely-1.8.5.dist-info/" \
  root@nebula.local:/usr/data/moonraker/moonraker-env/lib/python3.8/site-packages/Shapely-1.8.5.dist-info/
```

Verify with Moonraker's interpreter, not Entware's `python3`:

```sh
/usr/data/moonraker/moonraker-env/bin/python -c \
  'import shapely; print(shapely.__version__, shapely.geos.geos_version_string)'
```

It should print `1.8.5 3.9.5-CAPI-1.14.5`. Object processing runs in a `metadata.py`
subprocess, so no Moonraker restart is needed; the next uploaded G-code uses the new install.
Check `printer_data/logs/moonraker.log` for `Performing Object Processing` and the generated
`EXCLUDE_OBJECT_DEFINE` lines.

Two device-specific fixes are baked into the script:

- **Hard-float FP64, nan2008.** The pad's system libc and Python use the
  `EF_MIPS_NAN2008` FP64 ABI, so GEOS is built with
  `-mcpu=mips32r2+nan2008 -mfp64` for `mipsel-linux-gnueabihf.2.29`. A soft-float build
  looks fine until GEOS touches floating point.
- **Loader name.** Zig's glibc C++ link records `NEEDED ld.so.1`, but the pad's loader is
  `/lib/ld-linux-mipsn8.so.1`. The script runs
  `patchelf --replace-needed ld.so.1 ld-linux-mipsn8.so.1`, which rewrites both the
  `DT_NEEDED` entry and its matching `Verneed` record, so glibc reuses the already-loaded
  dynamic linker and its `__tls_get_addr@GLIBC_2.3`. Removing only the `NEEDED` entry
  aborts startup with `_dl_check_map_versions: Assertion 'needed != NULL' failed`.

The libraries keep an `$ORIGIN` runpath so `shapely/.libs` is found relative to the module,
whatever path Moonraker's venv lives at.

## Known limitations

- No PAM, no syslog-based auth auditing, no seccomp sandbox.
- SFTP has had only a basic check. Both SFTP service types point at the SSH port, so they
  work only if the SFTP client connects over SSH on that port.
- The packages aren't signed.
- `mdns-announce` uses the first non-loopback IPv4 interface it finds. If the pad has more than
  one active interface, pass `-i <ipv4>` in `/etc/init.d/S42mdns` to choose.
- `mdns-announce` was tested against macOS `dns-sd` from a development Mac. It hasn't been
  checked on the pad's network yet.
- The Moonraker entry points at its API, not a web page, so a browser opening it shows JSON.
- Port 9999 is still unidentified and isn't announced.

## Building from source

Requires [Zig](https://ziglang.org/) 0.17.x (`brew install zig` on macOS), python3, and curl.

```sh
./build/build.sh    # fetches zlib, OpenSSL, OpenSSH; builds static MIPS binaries and the .ipk files
```

The build works in `~/nebula-build` by default (set `WORK=` to change that). The script stages
the binaries for `openssh-nebula`, the mDNS responder for `nebula-mdns`, and the scripts for
`nebula-printerwatch`, then writes all three `.ipk` files.

## Licenses

OpenSSH is under its own BSD-style licenses, OpenSSL under Apache-2.0, and zlib under the zlib
license. See the upstream projects for the full text.
