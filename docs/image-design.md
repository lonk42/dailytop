# Image design

Why each stage does what it does. The Dockerfile keeps comments to one line; this is
where the reasoning lives. For symptoms and fixes see
[troubleshooting.md](troubleshooting.md); for build args see [building.md](building.md).

## Stage graph

```
base ──> desktop ──> full
     │           └──> k8s
     └──> coder
```

`coder` branches off `base`, not `desktop`, so it does not inherit the lock screen, the
flatpak runtimes or the NVIDIA hooks and needs nothing disabled or reverted afterwards.
It also means no `RUN --security=insecure` instruction is in coder's build graph, so
`--target coder` builds with plain `docker build` and no BuildKit entitlement.

## Conventions

**Every `sed` is grep-guarded.** The guard asserts the upstream line is still what we
think it is, before and after. A guard failure means the base changed — revalidate the
patch, or delete it if upstream fixed the bug. Never loosen a guard to get a build
passing; that failure is the removal signal.

**Anything environment-specific is a build arg or runtime env with a neutral default.**
Nothing about one deployment belongs in the Dockerfile body.

**s6 services park rather than exit.** An s6 longrun that exits is restarted immediately
and forever, which is the [`svc-docker` failure
mode](troubleshooting.md#svc-docker-restart-loop-stacks-tmpfs-on-tmp) in miniature. A
parked service with one clear log line is the safe failure: the desktop still comes up.

### The init hooks

`/custom-cont-init.d` runs after `init-adduser`/`init-config` and before any `svc-*`, so
every service sees whatever these change. Verified against the compiled s6-rc database
rather than assumed:

```bash
s6-rc-db -c <db> all-dependencies init-custom-files | grep -x init-selkies-config
```

| Hook | Stage | Purpose |
|---|---|---|
| `00-ca-certs.sh` | base | [Trust mounted CAs](#extra-ca-trust) |
| `01-set-passwords.sh` | desktop | [Account passwords from `$USER_PASSWORD`](#account-passwords) |
| `02-nvidia-proc-unmount.sh` | desktop | [Restore `/proc` for bwrap](#nvidia-proc-overmount-breaks-flatpak) |
| `03-nvidia-flatpak-gl.sh` | desktop | [Match the host driver](#nvidia-flatpak-gl-extension) |
| `04-no-gpu.sh` | coder | [Neutralise the GPU autodetect](#neutralising-the-gpu-autodetect) |
| `05-unpriv-passwd.sh` | coder, `UNPRIVILEGED=true` only | [A passwd entry for an arbitrary uid](unprivileged.md#what-the-image-changes) |
| `06-nvidia-gbm-link.sh` | desktop | [The GBM backend, in Fedora's libdir](#nvidia-libraries-land-in-the-wrong-libdir) |
| `07-config-owner.sh` | base | [Hand the seeded dotfiles in a fresh `/config` to `PUID`](#ownership-of-a-fresh-config-volume) |
| `08-glycin-sandbox.sh` | base | [Load icons where bwrap cannot run](#gtk-icon-loading) |
| `09-firefox-vaapi.sh` | desktop | [Firefox hardware decode prefs](#firefox-egl-on-x11-then-vaapi) |

## base

### The base pin

`WEBTOP_BASE_IMAGE` is pinned to a specific LinuxServer release rather than the rolling
`:fedora-kde` tag, which drifts and silently relocates the session scripts the seds
patch.

The base installs a tagged selkies release, so bumping the pin is how a selkies fix arrives.
`package_versions.txt` in docker-webtop does not list selkies; `SELKIES_RELEASE` in docker-baseimage-selkies' Dockerfile does.
A daily workflow opens an issue when a newer base is published.
See [bumping the base pin](troubleshooting.md#bumping-the-base-pin).

### Extra CA trust

Certificates are mounted at runtime, never baked. Full rationale and behaviour in
[certs/README.md](../certs/README.md). In short: an internal CA is environment-specific,
so keeping it out of the image means one image works everywhere, a rotation needs no
rebuild, and a published image discloses nobody's infrastructure.

The hook is numbered `00-` because everything that touches the network is downstream of
it — notably `svc-coder-agent`, whose first act is curling the Coder access URL.

### Ownership of a fresh /config volume

An empty named volume is seeded from the image's `/config`, whose dotfiles belong to the uid `abc` was built with.
`PUID` then moves `abc` to another uid and leaves them behind, so `07-config-owner.sh` hands them over.

### GTK icon loading

GTK loads images through glycin, which runs each loader inside `bwrap`.
glycin tests whether `bwrap` works and skips the sandbox when it does not, but it recognises only certain error messages.
Under AppArmor, which containerd applies to unprivileged pods on Debian and Ubuntu nodes, `bwrap` fails with a different one:

```
bwrap: Failed to make / slave: Permission denied
```

glycin takes that as a working sandbox, every image fails to load, and a GTK 3 application such as clipit aborts on its first icon.

`08-glycin-sandbox.sh` runs the same kind of `bwrap` command as the session user at start, and sets `GLYCIN_DISABLE_SANDBOX` when it fails.
A container where `bwrap` works, such as a privileged one, keeps the sandbox.
Setting the variable on the container skips the test.

The base installs a `proot` stand-in at `~/.local/bin/bwrap` and names it in `BWRAP`.
glycin reads neither: it takes `bwrap` from the session's `PATH`, which does not include `~/.local/bin`.

### Terraform and k9s use curl, not wget

Both `wget` and `unzip` arrive via `BASE_PACKAGES`, and the download step must survive
`--build-arg BASE_PACKAGES=""`. `curl` is part of the upstream base (its own mod-init
uses it), so it is always present; `unzip` is installed on demand, which is a no-op in a
default build.

The same step fetches `oc` and `argocd`. Two details there:

- **Only `oc` is extracted from the OpenShift client tarball**, which also contains a
  `kubectl`. `/usr/local/bin` precedes `/usr/bin` on `PATH`, so extracting the whole
  archive would shadow Fedora's `kubectl` with whatever version that OpenShift release
  happened to vendor.
- **`oc` uses a different architecture spelling.** `TARGETARCH` is `amd64`/`arm64` and
  the mirror's path component is `x86_64`/`arm64`, so `amd64` is remapped and everything
  else passes through.

### H.264 and HEVC decoding

Fedora's `libavcodec-free` leaves out the H.264 and HEVC decoders.
Firefox's VAAPI path goes through libavcodec, so without them it decodes H.264 on the CPU through openh264, whatever the GPU.
`INSTALL_FREEWORLD_CODECS` installs `libavcodec-freeworld` from RPM Fusion, which the base already enables.
On an RTX 3070, a 1080p60 H.264 video took 69% of a core without it and 1% with it.
Set it to `false` where the codec patents are a concern.

### The cloud CLIs

`az`, `opentofu`, `kustomize`, `rclone`, `restic` and `s3cmd` are all in Fedora's repos
and ride in on `BASE_PACKAGES`; `awscli2` was already there. Only `gcloud` needs a vendor
repo, so it gets its own `INSTALL_GCLOUD` switch alongside `INSTALL_VSCODE` — it is
installed with `google-cloud-cli-gke-gcloud-auth-plugin`, without which `kubectl` cannot
authenticate to GKE.

They are not free: `azure-cli` is ~627 MB across 137 packages (the whole
`python3-azure-*` stack) and `google-cloud-cli` a further ~449 MB for its bundled Python.
Set `INSTALL_GCLOUD=false` and drop the unwanted names from `BASE_PACKAGES` to get that
back.

### Defaults for selkies range settings

A selkies `range` setting holds the bounds a client may choose between and the value it starts on.
Both go in the one variable, comma-separated: `SELKIES_FRAMERATE=30,8-120` starts at 30 and allows 8 to 120.
A span alone (`8-120`) or a start alone (`30`) sets only that part, and a span of one value (`30-30`) locks the setting.

The range settings and their stock starting values:

| Variable | Stock span | Starts at |
|---|---|---|
| `SELKIES_FRAMERATE` | 8-240 | 60 |
| `SELKIES_VIDEO_CRF` | 5-50 | 25 |
| `SELKIES_VIDEO_BITRATE` | 100-1000000 | 8000 |
| `SELKIES_JPEG_QUALITY` | 1-100 | 40 |
| `SELKIES_PAINT_OVER_JPEG_QUALITY` | 1-100 | 90 |
| `SELKIES_VIDEO_PAINTOVER_CRF` | 5-50 | 18 |
| `SELKIES_VIDEO_PAINTOVER_BURST_FRAMES` | 1-30 | 5 |

### Clipboard history with clipit

`clipit` is a GTK clipboard manager.
It is started with `GDK_BACKEND=x11`, so it watches the clipboard through Xwayland:
a Wayland client can only read the clipboard while it has focus, which no clipboard
manager ever does.

kwin bridges the two selections in one direction on its own.
A copy made in an X11 client reaches the Wayland clipboard at once, and clipit records
it at once.
A copy made in a Wayland client reaches Xwayland only when an X11 window is next
activated, so it enters clipit's history at that point rather than when it was copied.
Firefox is an X11 client here, since `startwm_wayland.sh` exports `MOZ_ENABLE_WAYLAND=0`.

Nothing in this session reads `/etc/xdg/autostart`.
There is no plasma-session and no `systemd --user`, so the entry the package ships never fires.
clipit is backgrounded from `start_session()` in `startwm_wayland.sh` instead, beside the [lock screen helper](#the-kde-lock-screen), which is the only place the session bus, `DISPLAY` and `WAYLAND_DISPLAY` are all set.

Plasma's system tray renders StatusNotifierItems, and clipit's tray icon is XEmbed, so it needs `xembedsniproxy`.
The base launches the proxy as soon as kwin's Wayland socket exists, before Xwayland accepts connections, and with no X server it aborts.
The startup script starts it again once the X display answers and plasmashell owns `org.kde.StatusNotifierWatcher`, unless one is already running.
The tray icon is the way into the history: clipit's global hotkeys are X11 key grabs and
fire only while an X11 window has focus.

`INSTALL_CLIPIT=false` leaves it out of the image.
`CLIPIT_AUTOSTART=false` keeps it installed and stops it starting with the session.

### Konsole session restore with kontinue

[konsole-kontinue](https://github.com/lonk42/konsole-kontinue) saves Konsole's tabs,
splits, working directories and scrollback, and rebuilds them when Konsole next opens.
A container desktop is restarted for reasons that have nothing to do with the work in it
— an image bump, a node drain, a compose edit — and the terminals are what that costs.
`kontinue watch` runs for the session: it snapshots on a timer, and restores when the
first Konsole appears.

It is installed from a pinned git tag with `--no-deps`.
Its two dependencies, `dbus-python` and `PyGObject`, are on PyPI as source only and would
pull the dbus, glib, girepository and cairo headers into the image to build; Fedora ships
both built, as `python3-dbus` and `python3-gobject`.
The install runs `/usr/bin/python3` by path rather than `python3`, which is selkies'
virtualenv — first on `PATH` in this base, and not where a desktop tool belongs.

**Scrollback is only saved when Konsole writes it to a file**, which is the unlimited
history setting.
Konsole's compiled-in default keeps 1000 lines in memory and none on disk, so with it a
snapshot silently stores nothing.
The image ships `/usr/share/konsole/dailytop.profile` with `HistoryMode=2` and names it
in `/etc/xdg/konsolerc`.
Both are the system-wide layer of the XDG search: a profile in `/config` and a
`DefaultProfile` in the user's own `konsolerc` still win.
Unlimited history is also unbounded disk in `~/.cache/konsole` for as long as a pane
lives, which is the trade the feature is.

kontinue is backgrounded from `start_session()`, beside [clipit](#clipboard-history-with-clipit), so a fresh `/config` gets a watcher with nothing to install.
`start_session()` also runs the user's `~/.config/autostart`, so where `kontinue install` has written an entry the startup script exits and leaves the watcher to it.
Two watchers would share one snapshot store and log, and both would restore into the same Konsole.
The session is redirected to `/dev/null`, so the startup script sends the watcher's log, which is its whole account of what it saved and restored, to `$XDG_STATE_HOME/kontinue/watch.log`.

**Leave Konsole's "run all windows in a single process" alone.** Konsole registers
`org.kde.konsole-<pid>` per process, which is what kontinue discovers, and a
single-instance Konsole registers `org.kde.konsole` with no pid — invisible to it.
Restores are unaffected either way, since `kontinue restore` launches `konsole --separate`.

`INSTALL_KONTINUE=false` leaves out the tool, the profile and the `konsolerc` default.
`KONTINUE_AUTOSTART=false` keeps it installed and stops the watcher starting with the
session; `KONTINUE_INTERVAL` is the snapshot period in seconds, and so is how much a
restart can lose.


## desktop

### Flatpak apps in the KDE menu

The session is launched from `/defaults/startwm_wayland.sh`, not a login shell, so
`/etc/profile.d/flatpak.sh` — which normally adds the flatpak export dirs to
`XDG_DATA_DIRS` — is never sourced. plasmashell and `kbuildsycoca6` therefore never scan
`/var/lib/flatpak/exports/share/applications` and flatpak apps do not appear in the
menu.

Baking `XDG_DATA_DIRS` as container-wide env makes every process see it. It is
idempotent: the profile.d snippet will not double-add paths already present, so login
shells stay correct too. The order matches profile.d's own output — user install, system
install, then base.

### Claude Desktop

Anthropic publishes the Linux desktop app as a `.deb` for Ubuntu and Debian only.
Their [install
documentation](https://code.claude.com/docs/en/desktop-linux) lists Fedora and RHEL as
unsupported, so an apt repository is the only first-party route and this base cannot use
it.

The image installs `claude-desktop-unofficial` from `pkg.claude-desktop-debian.dev`.
Since v3.0.0 that project repackages Anthropic's official Linux `.deb`; earlier versions
converted the Windows installer.
The package is named `-unofficial` so it can be installed alongside Anthropic's own
`claude-desktop`, and it carries `Provides: claude-desktop`.
The binary is `claude-desktop-unofficial`.

`dnf -y makecache` is what imports the repository signing key.
Without `-y` the import prompt is answered `N` in a build, `dnf` reports `repomd.xml GPG
signature verification error: Signing key not found`, and exits 0 with unverified
metadata cached.

`INSTALL_CLAUDE_DESKTOP=false` leaves it out.
Switch to Anthropic's own repository if they publish one for Fedora.


### NVIDIA proc overmount breaks flatpak

The nvidia-container-toolkit bind-mounts a tmpfs over `/proc/driver/nvidia/params` at
container creation. That overmount hides part of `/proc`, which trips the kernel's
`mount_too_revealing` check: an unprivileged user namespace can no longer mount a fresh
procfs. flatpak's bwrap sandbox does exactly that in its new PID namespace, so every
`flatpak run` dies with:

```
bwrap: Can't mount proc on /newroot/proc: Operation not permitted
error: ldconfig failed, exit status 256
```

Unmounting it as root at startup restores full `/proc` visibility. Harmless when the
overmount is not there, i.e. without the NVIDIA runtime.

### NVIDIA flatpak GL extension

The extension ref encodes the driver version exactly (`610.43.02` →
`nvidia-610-43-02`), and a mismatch is quiet: flatpak apps start, but `libcuda.so.1` and
`nvidia_drv_video.so` fail to resolve inside the sandbox and GPU acceleration is dead.

Resolving it at startup rather than baking a version keeps the image host-agnostic — the
same image runs on any host, and a host driver bump needs no rebuild. The cost is a
one-off flathub download on the first start of each new container, since
`/var/lib/flatpak` is image state rather than `/config`.

It runs after `02-` because the extension's `apply_extra` step needs a working bwrap,
which needs the overmount gone. Check a mismatch with:

```bash
nvidia-smi --query-gpu=driver_version --format=csv,noheader
flatpak list --runtime | grep nvidia
```

The extension is deliberately not installed at build time: flatpak cannot resolve the
ref without knowing the host driver, and there is no GPU in the builder.

### NVIDIA libraries land in the wrong libdir

The container runtime injects the userspace driver into the *node's* library layout.
On a Debian or Ubuntu node that is `/usr/lib/x86_64-linux-gnu`, and on an Arch host `/usr/lib`; this image is Fedora, whose libgbm searches only `/usr/lib64/gbm` for a GBM backend.
Without one, selkies cannot allocate a buffer on the GPU and starts an X11 session with Mesa in software:

```
GPU: nvidia on /dev/dri/renderD128, unusable: Failed to allocate GBM buffer
```

`06-nvidia-gbm-link.sh` locates `libnvidia-allocator.so.1` at startup and links it as `/usr/lib64/gbm/nvidia-drm_gbm.so`, so the fix tracks whatever driver version the host runs and needs no mount of the driver directory.
It is in `desktop`, so `full` and `k8s` both carry it.
selkies finds the backend by itself and hands it to its own session through `GBM_BACKENDS_PATH`.
Firefox started from outside that session, over sshd or `docker exec`, inherits no such variable and decodes video on the CPU without the link.
It does nothing when no driver was injected.

The GL and EGL cores need no link: `/usr/lib/x86_64-linux-gnu` is on the loader path, and `libEGL_nvidia`/`libGLX_nvidia` resolve their `libnvidia-*` cores from there.

### Firefox: EGL on X11, then VAAPI

Firefox runs under XWayland here, because the base exports `MOZ_ENABLE_WAYLAND=0`.
It has no GLX backend, so on X11 it is EGL or software.
The native-Wayland path used to freeze against this kwin; Firefox 162 on kwin 6.8.4 ran with it, and decoded video on the GPU.

NVIDIA's EGL-on-X11 support lives in two external platform libraries, `libnvidia-egl-xcb.so.1` and `libnvidia-egl-xlib.so.1`.
`nvidia-container-toolkit` does not inject them, and the base's `egl-x11` package provides them with their glvnd configs, so nothing has to be mounted.
Without them Firefox lands on software WebRender, which disables all hardware video decode (`Hw codec disabled by gfxVars`).

`09-firefox-vaapi.sh` writes the prefs that turn VAAPI on for NVIDIA; without them Firefox decodes on the CPU.

`MOZ_DISABLE_RDD_SANDBOX=1` is required for VAAPI inside Firefox's RDD sandbox. It
weakens the sandbox around the media decoder process — acceptable for a single-user
desktop behind authentication. It has to be container environment, so `09-` can only warn
when it is missing.

The visible symptom of any of this being absent is a streamed desktop that is smooth
until a video plays and then caps out around 20fps: Firefox cannot paint frames faster,
so selkies has nothing more to encode.

H.264 and HEVC also need [the RPM Fusion decoders](#h264-and-hevc-decoding).
To check, play a video and look for `/dev/dri` among the RDD process's file descriptors:

```bash
ls -l /proc/$(pgrep -f -- '-contentproc.*rdd')/fd | grep -c /dev/dri   # 0 = software decode
```

### The KDE lock screen

`startwm_wayland.sh` launches kwin with `--no-lockscreen`. On Plasma 6 Wayland it is
kwin, not ksmserver, that registers the `org.freedesktop.ScreenSaver` DBus service, so
with that flag the KDE lock screen does nothing. Dropping the flag makes kwin
provide the locker.

Locking once at session start has no ordinary path.
plasmashell is launched directly inside a `dbus-run-session` from `startwm_wayland.sh`, so there is no startplasma/plasma-session and no logind session (`loginctl lock-session` does not work).
The only reliable route is the ScreenSaver DBus service driven from *inside* that session bus — hence a small helper backgrounded from `start_session()`, just before plasmashell, where `DBUS_SESSION_BUS_ADDRESS` is set.

The helper honours `LOCK_ON_STARTUP` so a deployment that authenticates users ahead of
the stream can turn it off at runtime.

> The lock screen is only usable if the `abc` account has a password. Enabling it with
> no password produces an unopenable desktop. See [account
> passwords](#account-passwords).

### Account passwords

Not baked into the image. They are applied at container start from `$USER_PASSWORD`,
which keeps the password out of git and out of the image layers while still giving the
lock screen an unlockable account. The heredoc delimiter is quoted so `${USER_PASSWORD}`
stays literal in the script and expands at container start.

`INSTALL_ACCOUNT_HOOK` is named to avoid tripping BuildKit's `SecretsUsedInArgOrEnv`
lint rule — it is a boolean switch, and no password is ever a build arg.

The hook lives in `desktop`, the same stage as the lock screen it serves, so `full` and
`k8s` both carry it and `coder` — which branches off `base` — has neither. `chpasswd`
needs root, so the hook logs a warning and leaves the accounts alone in an unprivileged
container; there is no lock screen in the variant built that way.

## full

### Docker-in-Docker

From `ls311` the base ships no Docker.
Its `svc-docker` downloads the latest static Docker, buildx and compose at every container start, unless `dockerd` is already on `PATH`.
This image installs those three at build time instead, pinned by `DOCKER_VERSION`, `BUILDX_VERSION` and `COMPOSE_VERSION`, so a start needs no network and the version does not drift between recreates.
The build checks that upstream's skip condition is still the line it relies on.

`/etc/docker/daemon.json` turns off the containerd snapshotter and pins the inner bridges to `DIND_ADDRESS_POOL`; [why the pool](troubleshooting.md#the-nested-dockerd-takes-the-containers-network-down).

With `INSTALL_DIND=false` the service is **removed** instead, which is what `k8s` and `coder` do.

The container also has to run `privileged`. Upstream's `svc-docker` probes for
`/dev/cpu_dma_latency`, a device node that only a privileged container has, and execs
`sleep infinity` when it is missing. `s6-svstat` then reports the service `up`, nothing
reaches the log, and the symptom is a docker CLI with no daemon behind it:

```bash
pgrep -a dockerd; ls -l /dev/cpu_dma_latency   # both empty = the probe failed
```

`docker-compose.yaml` sets it. A deployment that cannot grant it wants
`INSTALL_DIND=false` instead — the service parks either way, but removal is the
honest form of it.

`svc-docker` also parks when `/var/run/docker.sock` already exists, which is meant for a socket mounted from the host.
A `dockerd` that is killed, by the OOM killer for example, leaves its socket behind, so Docker stays off until the container is recreated.

### sshd

Runs unprivileged as `abc`, which is why the shipped config is key-only:
password/PAM authentication needs root. Put your public key in
`/config/.ssh/authorized_keys`. Host keys are generated into `/config` on first start,
so they survive container replacement. Override the config with `SSHD_CONFIG` at
runtime.

## k8s

### AV1

YouTube serves AV1 to any browser claiming support, and software dav1d decode is the lag
this variant exists to avoid. NVIDIA AV1 hardware decode only arrived with
Ampere, so on Pascal and Turing cards disabling AV1 makes YouTube fall back to VP9,
which those cards decode in hardware. Set `FIREFOX_DISABLE_AV1=false` on Ampere or newer.

It is a runtime environment variable read by `09-firefox-vaapi.sh`, not a build arg, so
one image serves both card generations. `k8s` defaults it to true; everywhere else it
defaults to false.

## coder

### The agent is a service, not the entrypoint

Coder's stock docker/kubernetes templates make `coder_agent.init_script` the container
ENTRYPOINT. That cannot work here: s6-overlay is PID 1 and owns the whole Wayland
session tree, so overriding the entrypoint gets you an agent and no desktop. The agent
runs as one more s6 longrun instead, and the template hands the init script in as an env
var — so your template must set **no** command or args on the container.

### The init script must be base64

s6-envdir [truncates every env value at the first
newline](troubleshooting.md#container-env-is-truncated-at-the-first-newline). A
multi-line init script passed as a plain env var arrives as just its shebang, the agent
never starts, and the failure looks like nothing happening — no error, no log.
Base64 is single-line, so it survives.

Decoding to a *file* rather than piping into a shell also keeps s6 supervising the agent
directly: the init script ends in `exec ./coder agent`, so with an exec'd file the final
process is the agent itself and not a shell wrapping it.

The agent runs as `abc` with `HOME=/config` — this image's home is `/config`, not
`/home/coder`, so the workspace volume must be mounted there. The desktop env is
exported too, so anything launched from `coder ssh` or the web terminal lands on the
running stream instead of failing with "cannot open display".

`DISPLAY=:0` tracks current bases; it was `:1` on older ones and [it will move
again](troubleshooting.md#the-x-display-number-changes-between-base-versions).

### CPU encode is baked in

`SELKIES_ENCODER=h264enc,jpeg` with `SELKIES_USE_CPU=true|locked`: software H.264, then JPEG.
A name selkies does not know is skipped without an error, so an outdated name drops the stream to JPEG; see [the encoder model](troubleshooting.md#the-encoder-model-read-this-first).
`SELKIES_USE_CPU` must be `true|locked`, not a bare `locked`.

### Neutralising the GPU autodetect

"No GPU here" is not true in practice: a privileged container gets the host's `/dev`, so on a GPU node the render node and `/dev/nvidia*` leak in with no userspace driver behind them.
selkies then starts an X11 session, or kwin opens the node, and the stream is blank while everything reports success.

`04-no-gpu.sh` removes those device nodes, but only ones on the container's own `/dev` tmpfs, never a bind mount of the host's.
It also deletes `DRI_NODE`/`DRINODE`/`SELKIES_RENDER_DRI` and sets `SELKIES_AUTO_GPU`/`AUTO_GPU` to `false`, two env families with **opposite polarity**.
The full analysis is in [blank flat-colour desktop: the compositor's GPU probe](troubleshooting.md#blank-flat-colour-desktop-the-compositors-gpu-probe).

`LIBGL_ALWAYS_SOFTWARE=1` keeps *applications* off a driverless render node too.

### Sandboxing for Chromium and VS Code

`chrome-sandbox` is not setuid in the base, and a seccomp filter blocks the user-namespace
fallback, so both abort or fail to start wherever a filter is active — which includes a
stock `docker run` (`Seccomp: 2`), not just a restricted pod.

The base's own `wrapped-chromium` passes `--no-sandbox --test-type` unconditionally, and
only for its own menu launcher. This stage covers the two paths it misses, testing
`/proc/1/status` for `Seccomp: 0` at runtime instead: an appended
`/etc/chromium/chromium.conf` line, so a bare `chromium-browser` is covered, and a
`/usr/local/bin/code` wrapper that the `code` desktop entries are repointed at
(`/usr/local/sbin` is a symlink to `bin`, so it wins in `PATH` too).

Deciding at runtime rather than baking the flag in means **a privileged container keeps
its sandbox** on those two paths. Do not simplify these to an unconditional
`--no-sandbox`. The menu launcher follows upstream and has no sandbox either way.

### No HTTP basic auth

The base passes `--enable-basic-auth=true` to selkies whenever `PASSWORD` is set.
Coder already authenticates every request at its proxy before it reaches the workspace, so that is a second login prompt guarding a port only Coder can route to.
This stage removes that branch from `svc-selkies/run`, which makes `PASSWORD` inert here.
Run this image standalone with `:3000` published and there is no password in front of it: the desktop is only as private as the network path to it.

### TLS material lives in /run

selkies self-signs into its `--https-cert` path when that is empty and reuses whatever it finds there afterwards.
The base points it at `/config/ssl`, the user's mount, which makes an ephemeral service credential part of the persisted workspace.
A volume that came from another uid leaves `cert.key` (mode 600) unreadable, and selkies exits on it with both ports and the desktop down; see [troubleshooting](troubleshooting.md#selkies-exits-on-the-certificate-in-config).

This stage points selkies at `/run/ssl` instead, so the certificate is created fresh each start by whichever uid is running.
`/run` is already required to be writable ([an `emptyDir` on it is fatal to omit](unprivileged.md#what-the-deployment-must-supply)), so this needs nothing new from the deployment.

The other stages keep `/config/ssl`: there the certificate is one a human accepts an exception for in a browser, and regenerating it on every restart re-prompts them.

### Running unprivileged

`UNPRIVILEGED=true` builds this stage to run as any non-root uid with no capabilities.
It is off by default because it makes `PUID`/`PGID` inert and relaxes group permissions on paths the init scripts write.
What it changes, what the deployment must supply, and why `SETUID`/`SETGID` cannot help: [unprivileged.md](unprivileged.md).
