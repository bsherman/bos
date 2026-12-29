# bOS

[![bOS Build Desktop](https://github.com/bsherman/bos/actions/workflows/build-desktop.yml/badge.svg)](https://github.com/bsherman/bos/actions/workflows/build-desktop.yml)
[![bOS Build Server](https://github.com/bsherman/bos/actions/workflows/build-server.yml/badge.svg)](https://github.com/bsherman/bos/actions/workflows/build-server.yml)

These are my personal Universal Blue image builds, customized with a few extras to make life good on my family's laptops and home servers.

The name is intentionally ambiguous and fun.  Is it "boss", or "bee-O-S", or "bee-aws"?


## Under the Hood

There's a single image name `bos` with multiple tags. The idea is, *I run **bOS** for all my use cases.*


### Desktops

Desktop(and laptop) images are built upon [Bazzite](https://github.com/ublue-os/bazzite).

**KDE variants** (default Bazzite desktop):

- `bos:bazzite` - a Bazzite (KDE)
- `bos:bazzite-nvidia` - Bazzite (KDE) with the NVIDIA open driver for Turing and newer GPUs

**GNOME variants**:

- `bos:bazzite-gnome` - a Bazzite (GNOME)
- `bos:bazzite-gnome-nvidia` - Bazzite (GNOME) with the NVIDIA open driver for Turing and newer GPUs

### Servers

Server images are built upon [uCore](https://github.com/ublue-os/ucore).

- `bos:ucore` - a uCore stable image with ZFS support
- `bos:ucore-nvidia` - a uCore stable image with ZFS and Nvidia support
- `bos:ucore-hci` - a uCore HCI stable image with ZFS support (adds hypervisor to uCore)
- `bos:ucore-hci-nvidia` - a uCore HCI stable image with ZFS and Nvidia support (adds hypervisor to uCore)
- `bos:ucore-minimal` - a uCore minimal stable image with ZFS support
- `bos:ucore-nano` - a stable-only prototype for a smaller uCore base.
  Keeps ZFS and leaves out Tailscale, Intel GPU compute, and the extra bOS tools.
  Adds Wi-Fi, with firmware for common adapters.
  Tailscale and other tools are available as [extensions](#extensions-on-ucore).

On a wired host with an unused Wi-Fi adapter, `network-online.target` can be about 6 seconds later at boot. Running `nmcli radio wifi off` removes that delay.

Server images do not include compilers or debuggers. Every one of them offers
the `dev` and `debug` [extensions](#extensions-on-ucore) instead.

## How to Install

Use the installation method for the respective upstream, Bazzite, uCore, etc.

Then switch to **bOS** with a command like:

```
sudo bootc switch --enforce-container-sigpolicy ghcr.io/bsherman/bos:TAG
```

### Extensions on uCore

The server images list extensions from
[bos-sysexts](https://github.com/bsherman/bos-sysexts), all disabled:

- `dev` (GCC, Make, CMake, Python packaging tools) and `debug` (GDB, strace,
  perf, Valgrind) are available on every server image.
- `bos:ucore-nano` lists all the others too, such as Tailscale. New ones arrive
  with image updates. The larger images already include some of these packages,
  so they do not offer them as extensions.

For example, to install the development tools:

```
updex features list --component bos
sudo updex features enable dev --component bos --now --no-refresh
sudo systemctl reboot
```

Without `--now`, the extension is downloaded on the next `updex-update.timer`
run, and is active after the reboot that follows.

If you copied the definitions to `/usr/local/lib/sysupdate.bos.d` or
`/etc/sysupdate.bos.d` before, those copies override the ones in the image.
To follow the image, remove their `*.feature` and `*.transfer` files. Keep the
`*.feature.d` directories in `/etc/sysupdate.bos.d`, which record the features
you enabled with `updex`. If you enabled one by editing its `.feature` file,
enable it again with `updex`.

#### Extension signatures

The server images include the public key that signs the bos-sysexts releases, in
`/usr/lib/systemd/import-pubring.gpg`. It is not the key that signs the bOS
images. Its fingerprint is:

```
F9BA DF4F AA3C 4815 32AE  7E7D 6429 F5D0 E5DD AACA
```

`updex` does not check signatures by default yet, because the definitions set
`Verify=false`. Add `--verify` to check them for one command:

```
sudo updex features update --component bos --verify
```

If `/etc/systemd/import-pubring.gpg` exists, `updex` uses only that file and
ignores the one in the image. To trust another key as well, put both keys in it.

systemd's own tools, such as `systemd-sysupdate`, do not use the key in the
image. They do trust every key in `/etc/systemd/import-pubring.gpg`, unless
`/etc/systemd/import-pubring.pgp` exists.

## Verification

These images are signed with sigstore's [cosign](https://docs.sigstore.dev/cosign/overview/) using. You can verify the signature by running the following command:

```
cosign verify --key cosign.pub ghcr.io/bsherman/bos:TAG
```

## Build Scheduling

Scheduled builds compare each variant's exact upstream image digest with the
digest recorded on its signed published image, and skip variants that haven't
changed. See [docs/design/build-scheduling.md](docs/design/build-scheduling.md)
for the full mechanism and [ADR-0003](docs/adr/0003-digest-based-conditional-rebuild-scheduling.md)
for why.

## DIY

This repo was built on the [Universal Blue Image Template](https://github.com/ublue-os/image-template) though it's been added to significantly.

That template can be used to extend any image you like, Aurora, Bazzite, Bazzite, uCore or even **bOS** so you can make your own ***bOS***!

Also, if you just want to tinker, the images built here can be built locally using [`just`](https://just.systems/) and the provided `Justfile`.

```
# example
just build bazzite
```

## Development Structure

The build system is intentionally straightforward:

- `build.sh` — Main build entrypoint (executed inside the container during the build)
- `build_scripts/` — Individual scripts for package installation, configuration changes, signing, cleanup, and helpers
- `system_files/` — Overlay files and configs merged into the image (shared + desktop/server specific)
- `Justfile` — Local development commands (`just build`, `just lint`, `just format`, etc.).
  Image variants and build metadata are defined in `images.yaml`.
- `Containerfile` — Minimal definition that copies everything and invokes `build.sh`

See [docs/README.md](docs/README.md) for architecture decisions, design docs,
specs, and plans. `AGENTS.md` holds the conventions coding agents follow in
this repo (`CLAUDE.md`/`GEMINI.md`/`.github/copilot-instructions.md` are
symlinks to it).
