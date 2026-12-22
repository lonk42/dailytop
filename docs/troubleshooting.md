# Troubleshooting

Notes on the LinuxServer webtop / selkies stack. Most of these are failures where
**everything reports success** and the only symptom is that something looks wrong, so
the diagnostic step matters more than the fix.

Logs live **only** in the container's stdout — `docker logs <container>` or
`kubectl logs <pod>`. There is no journal and nothing on disk inside the container.

- [The encoder model (read this first)](#the-encoder-model-read-this-first)
- [Blank flat-colour desktop: the compositor's GPU probe](#blank-flat-colour-desktop-the-compositors-gpu-probe)
- [NVIDIA: exposing devices is not injecting the driver](#nvidia-exposing-devices-is-not-injecting-the-driver)
- [What `privileged` actually buys: unmasked `/proc`](#what-privileged-actually-buys-unmasked-proc)
- [Container env is truncated at the first newline](#container-env-is-truncated-at-the-first-newline)
- [`svc-docker` restart loop stacks tmpfs on `/tmp`](#svc-docker-restart-loop-stacks-tmpfs-on-tmp)
- ["Waiting for stream" — the VAAPI fd leak](#waiting-for-stream--the-vaapi-fd-leak)
- [Never restart selkies to fix the desktop](#never-restart-selkies-to-fix-the-desktop)
- [The window behind shows through](#the-window-behind-shows-through)
- [The nested dockerd takes the container's network down](#the-nested-dockerd-takes-the-containers-network-down)
- [Stuck modifier key](#stuck-modifier-key)
- [The X display number changes between base versions](#the-x-display-number-changes-between-base-versions)
- [Upstream patches carried here, and when to delete them](#upstream-patches-carried-here-and-when-to-delete-them)
- [Builds inside the desktop copy every layer](#builds-inside-the-desktop-copy-every-layer)
- [Build environment gotchas](#build-environment-gotchas)
- [Container hangs at `mod-init` on a tunnelled host (MTU)](#container-hangs-at-mod-init-on-a-tunnelled-host-mtu)

---

## The encoder model (read this first)

`SELKIES_ENCODER` is an ordered list, and the first entry is the encoder a client starts on.
Each full-frame encoder picks its own backend: NVENC or VA-API where the GPU behind `DRI_NODE` encodes that codec, software otherwise.

| Value | Encoder |
|---|---|
| `h264enc` | H.264: NVENC or VA-API on a GPU that carries it, x264 otherwise. `x264enc` is an alias |
| `h265enc`, `vp8enc`, `vp9enc`, `av1enc` | The same model for their codecs |
| `jpeg` | CPU, striped JPEG |

There are no `-striped` encoders.
**selkies skips a name it does not know without an error**, so `x264enc-striped,jpeg` streams JPEG.
The startup line names the encoder in use; read it after changing the list:

```
INFO:main:Selkies 2.3.0 starting: websockets transport, Wayland capture, encoder jpeg at 8-240 fps, ...
```

`SELKIES_USE_CPU=true|locked` forces software encoding whatever `DRI_NODE` says.
The `|locked` suffix stops the dashboard switching it back, and the value is the part before the `|`: write `true|locked`, not `locked`.

---

## Blank flat-colour desktop: the compositor's GPU probe

**Symptom:** a GPU-less image in a privileged container streams a blank frame, or a single flat colour (`#1b1b1b` with the default Plasma theme), while every process reports up.

**Cause:** a privileged container gets the host's GPU device nodes, `/dev/dri/*` and `/dev/nvidia*`, with no userspace driver behind them.
selkies' session launcher finds the GPU, cannot use it, and starts an X11 session instead of the Wayland one:

```
GPU: nvidia, unusable: No render node
[selkies-session] GPU: the compositor cannot reach it; starting X11 so the session keeps it
INFO:main:Selkies 2.3.0 starting: websockets transport, X11 (:0) capture, ...
```

Fedora KDE has no X11 session, so the stream is blank: 11 distinct colours measured.
`SELKIES_AUTO_GPU=false`, `AUTO_GPU=false` and deleting `DRI_NODE`/`DRINODE` do not prevent it, because the launcher probes the devices itself.
`SELKIES_WAYLAND_X11_FALLBACK=false` keeps the Wayland session on the Pixman renderer, but kwin then opens the render node itself and every frame is flat `#1b1b1b`: 4 distinct colours.

**Fix:** remove the nodes inside the container before any service starts.
The `coder` target's `/custom-cont-init.d/04-no-gpu.sh` does this as root, for every GPU character device on the container's own `/dev` tmpfs:

```
[custom-init] GPU-less variant: removed 9 GPU device node(s) this container inherited
GPU: none here
[Wayland] Renderer: software (Pixman), no render node.
```

The same container then streams a full Plasma desktop: 37,192 distinct colours.
A node on any other filesystem, such as a bind mount of the host's `/dev`, is left in place with a warning, and the desktop stays blank.

### The two variable families have opposite polarity

The hook also clears the GPU variables, which are read differently and are easy to get backwards:

- `DRI_NODE` / `DRINODE` / `SELKIES_RENDER_DRI` are read with **set-ness guards** (`[ -z ${DRI_NODE+x} ]`), so they must be **deleted**.
  An empty-but-set value still reads as "configured".
- `SELKIES_AUTO_GPU` / `AUTO_GPU` default to on, so **deleting them turns the probe ON**.
  They must be present and literally `"false"`.

A **privileged container gets the host's `/dev`**, so "there's no GPU in this pod, therefore nothing sets `DRINODE`" is false on any GPU-capable host:

```bash
docker run --rm --privileged <image> -c 'ls -l /dev/dri'
# crw-rw-rw- 1 root root 226, 128 /dev/dri/renderD128
# (unprivileged: "No such file or directory")
```

`init-selkies-config` then autodetects it and writes **both** `DRI_NODE` and `DRINODE` into `/run/s6/container_environment`.
`/custom-cont-init.d` runs **after** that autodetect and **before** any service, verified against the compiled s6-rc database:

```
init-selkies-config → init-video → … → init-custom-files → init-services → svc-*
s6-rc-db -c <db> all-dependencies init-custom-files | grep -x init-selkies-config   # matches
```

### Scoring a frame objectively

Eyeballing a dark desktop is unreliable, and there is no server-side screenshot to cross-check with.
**The browser is the only ground truth.**
Take a Playwright screenshot of the page and count its distinct colours with `magick shot.png -format '%k' info:`: **single digits = the bug, tens of thousands = a real desktop.**
Reading the canvas back with `drawImage` no longer works: it returns one colour on a full desktop.

A privileged local container reproduces the leak:

```bash
docker run -d --name dt --privileged --shm-size=2gb \
  -p 3010:3000 -p 3011:3001 -e PUID=1000 -e PGID=1000 <image>
```

Open **`https://<host>:3011/`**; on plain HTTP from another host the client refuses to start with `FATAL: Not in a secure context. WebCodecs require HTTPS.`
`localhost` counts as secure, so `http://localhost:3010/` works from the same machine.

---

## NVIDIA: exposing devices is not injecting the driver

`privileged: true` exposes the device nodes and `/proc/driver/nvidia`, but it **does not
inject the userspace driver**. Only the NVIDIA container runtime mounts `nvidia-smi`,
`libGLX_nvidia`, `libnvidia-allocator` (the GBM backend), `libcuda` and
`libnvidia-encode`. Without injection you get `MESA-LOADER: failed to open nvidia-drm …
nvidia-drm_gbm.so`, a fallback to software rendering, and no NVENC.

Required, on Docker:

```yaml
runtime: nvidia
environment:
  - NVIDIA_VISIBLE_DEVICES=all        # REQUIRED -- empty/unset ⇒ no injection at all
  - NVIDIA_DRIVER_CAPABILITIES=all    # needs compute,video (NVENC/CUDA) + graphics (EGL)
  - DRINODE=/dev/dri/renderD128
  - DRI_NODE=/dev/dri/renderD128      # ⇒ NVENC; zero-copy when == DRINODE
```

On Kubernetes the equivalent is `runtimeClassName: nvidia`.

**Confirm injection before debugging anything else:**

```bash
docker exec <container> nvidia-smi                              # must list the GPU
docker inspect -f '{{.HostConfig.Runtime}}' <container>          # must say: nvidia
docker logs <container> | grep -E 'Driver:|NVENC|Mode:'          # NVENC initialized
nvidia-smi dmon -s u                                            # ENC > 0 while streaming
```

If `nvidia-smi` works but GL is still llvmpipe, the image is missing EGL glue —
add `egl-wayland` / `libglvnd`.

Two further notes: GeForce Pascal has a low concurrent-NVENC-session cap (~2–3, fine for
one stream). And the **flatpak** NVIDIA GL extension ref encodes the exact host driver
version (`org.freedesktop.Platform.GL.nvidia-610-43-02`), so it cannot be baked into a
host-agnostic image — this repo installs it at container start instead
(`/custom-cont-init.d/03-nvidia-flatpak-gl.sh`). A mismatch is quiet: flatpak apps
start, but `libcuda.so.1` and `nvidia_drv_video.so` fail to resolve inside the sandbox.
Check with:

```bash
nvidia-smi --query-gpu=driver_version --format=csv,noheader
flatpak list --runtime | grep nvidia
```

---

## What `privileged` actually buys: unmasked `/proc`

flatpak's bwrap failure is about **`/proc` masking**, not capabilities. Measured against
this image with `bwrap --ro-bind / / --proc /proc --unshare-pid --unshare-user`:

| container settings | result |
|---|---|
| default | `No permissions to creating new namespace` |
| `seccomp=unconfined` | `bwrap: Can't mount proc on /newroot/proc` |
| `seccomp=unconfined` + `--cap-add SYS_ADMIN` | `Can't mount proc on /newroot/proc` |
| `seccomp=unconfined` + `--security-opt systempaths=unconfined` | **OK** |
| `--privileged` | **OK** |

Docker and Kubernetes mask 13 paths under `/proc` (`/proc/bus`, `/proc/fs`, `/proc/irq`,
`/proc/sys`, `/proc/kcore`, …) and those masks trip the kernel's `mount_too_revealing`
check. **`SYS_ADMIN` alone does not help.** The Kubernetes equivalent of
`systempaths=unconfined` is `securityContext.procMount: Unmasked` — a narrower grant
than `privileged: true`, and it avoids the `/dev/dri` leak described above. Keep
`privileged: true` only as a fallback.

If your image has no flatpaks at all (like the `coder` target), you need none of this.

---

## Container env is truncated at the first newline

s6-overlay exposes container env through `/run/s6/container_environment`, which
`with-contenv` reads via **`s6-envdir` — and that keeps only up to the first `\n` of
each value.** Any multi-line env var (a script, a PEM, a JSON blob) arrives as its first
line only, with **no error**.

Reproduce it in two lines:

```bash
mkdir /tmp/e && printf 'line1\nline2\n' > /tmp/e/FOO
/command/s6-envdir /tmp/e printenv FOO      # prints only "line1"
```

This is why the Coder agent init script is passed as `CODER_AGENT_INIT_SCRIPT_B64`:
base64 is single-line, so it survives intact. Verified failure mode without it: a 4-line
script arrives as just `#!/usr/bin/env sh`, the agent never starts, and it looks like
nothing happened.

Pass anything multi-line as base64 and decode it in the run script. Decoding to a
**file** and `exec`ing that (rather than piping into a shell) also matters when the
script ends in `exec <daemon>`: s6 then supervises the daemon directly instead of a
shell wrapping it.

Related: **an s6 longrun that exits gets restarted immediately, forever.** For services
that can be misconfigured, park (`exec sleep infinity`) with one clear log line instead
of exiting. See the next section for why that matters here.

---

## `svc-docker` restart loop stacks tmpfs on `/tmp`

From `ls311` the base ships no Docker: in a privileged container with `START_DOCKER=true`, the image default, `svc-docker` downloads static Docker binaries on first start and runs `dockerd`, and it parks on `sleep infinity` if the download fails.
`init-selkies-config` mounts one tmpfs on `/tmp` for it in that case.
The restart loop below is how earlier bases failed, and why `k8s` and `coder` remove the service.

The LinuxServer webtop base ships `svc-docker` (an s6 service running
`/usr/local/bin/dind` → `dockerd`) **enabled by default**.
Fedora's `moby-engine` does not depend on an OCI runtime, so whether one is present is a
property of the base that can change under you — `ls291` ships `runc`, earlier bases did
not.
Without `runc`, `dockerd` dies instantly:

```
error initializing buildkit: error creating buildkit instance: failed to find runc binary
```

and s6 restarts it **every ~4 seconds forever**.

**The noise is not the damage.** Each `dind` start mounts a tmpfs on `/tmp` and nothing
unmounts them, so they **stack** — one anonymous tmpfs over `/tmp` per restart (192
observed in one case). The session D-Bus socket lives at `/tmp/dbus-XXXXXXXX`, so it
gets buried, and the failure is confusing: `ss -xl` shows the socket `LISTEN`ing
while `ls /tmp` and even `find /` cannot see it, and anything written to `/tmp` vanishes
within seconds. Flatpak apps needing the session bus then fail **silently** — they exit
0 with no window and no error.

**Diagnose:**

```bash
grep -c " /tmp " /proc/self/mountinfo   # healthy = 1-2, and FLAT over time
pgrep -x dind                          # should find nothing
```

On an older base, any image without the docker toolchain must remove the service
(`rm /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker`).
The `INSTALL_DIND` build arg does that when false; when true, `full` [installs a pinned Docker](image-design.md#docker-in-docker).

---

## selkies exits on the certificate in `/config`

**Symptom:** no desktop and no stream; both ports refuse connections, `svc-selkies` restarts every few seconds, and the log repeats

```
ERROR:server:Certificate or private key file not found or incorrect. To use a self-signed certificate, ...
```

**Cause:** selkies self-signs into its `--https-cert` path when that is empty, and reuses whatever it finds there.
The base points it at `/config/ssl`, which is the user's volume, so the certificate outlives the container and its ownership does not have to match the uid now running.
A volume written under a different uid leaves `cert.key` (mode 600) unreadable; arbitrary-uid platforms hit this.

**Check** before changing anything:

```bash
kubectl exec <pod> -- ls -ln /config/ssl   # owned by a uid that is not yours
kubectl exec <pod> -- id
```

**Fix:** delete `/config/ssl` and restart; selkies regenerates it under the current uid.
The `coder` stage avoids the problem by pointing selkies at `/run/ssl` instead; see [TLS material lives in /run](image-design.md#tls-material-lives-in-run).
On `full` and `k8s` the certificate stays in `/config`, so a browser exception survives a restart.

---

## Firefox: cannot open display :0

**Symptom:** Firefox refuses to start with `Error: cannot open display: :0` while Chromium
and the rest of the desktop are fine. Seen only when running as a non-root uid.

**Cause:** three things lining up.

1. The base's `startwm_wayland.sh` creates Xwayland's socket directory with
   `sudo mkdir -p /tmp/.X11-unix`.
2. `sudo` cannot elevate in an unprivileged container — it is setuid, and
   `allowPrivilegeEscalation: false` sets `NoNewPrivs`. So the command fails and the
   directory is never created. (The session user could have created it unaided; `/tmp` is
   `1777`. The `sudo` is what breaks it.)
3. Xwayland has nowhere to bind its socket, so **there is no X display at all** — while
   the same script exports `DISPLAY=:0` and `MOZ_ENABLE_WAYLAND=0`, pinning Firefox to
   X11.

Chromium hides the problem because it uses the Wayland ozone backend and never touches
X. Any X11-only application fails the same way Firefox does.

**Check:**

```bash
ls -ld /tmp/.X11-unix      # missing = this bug
pgrep -a Xwayland          # nothing = confirmed
```

**Fix:** the pinned base creates the directory without `sudo`, and falls back to it only when that fails.
On an image built from an older base, `mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix` in the pod followed by a restart of the desktop is the same thing, or launch Firefox with `MOZ_ENABLE_WAYLAND=1` to bypass X entirely.

Leaving `MOZ_ENABLE_WAYLAND=0` alone is deliberate: X11 is the path the NVIDIA
[EGL-on-X11 VAAPI wiring](image-design.md#firefox-egl-on-x11-then-vaapi) depends on, and
that should not differ between stages for a reason this narrow.

---

## "Waiting for stream" — the VAAPI fd leak

Historical, on the Intel/VAAPI path: plain `x264enc` (VAAPI) **leaked
`/dev/dri/renderD128` fds on every browser reconnect** until the GPU ran out of encode
surfaces. The backend then logs success but emits no frames, and the browser shows
"Waiting for stream" indefinitely.

Symptom check: sample the `renderD128` fds held by the selkies PID across reconnect
cycles. A healthy encoder stays flat; a leaking one climbs and never releases. There is
no in-place way to drain the leak — fix the encoder choice instead of restarting.

The mitigation was `SELKIES_USE_CPU=true|locked`, to stay on the CPU.
This is a **VAAPI-specific** code path; NVENC is separate.

Measured on NVENC (RTX 2070 SUPER) across five browser reconnect cycles: total fds, `nvidia`/`dri` fds and dmabufs all flat at 73 / 29 / 8.
**NVENC does not leak.**

---

## No icons anywhere, and every flatpak fails with `Permission denied`

On a **fresh named volume** only. The menu has entries but none of them draw an icon, the
panel is bare, `flatpak run` exits `error: Permission denied`, and the log carries
`dconf will not work properly`.

Build-time tools run as root with `HOME=/config`, so `flatpak`, `terraform` and `vim`
leave root-owned `.cache`, `.config`, `.local`, `.terraform.d` and `.viminfo` in the
image. Docker seeds an empty named volume from the image, droppings and all, and `abc`
cannot write its own cache. Plasma silently renders no icon at all when it cannot create
`$XDG_CACHE_HOME/*.kcache`; `ksycoca` is written earlier and survives, which is why the
menu keeps its entries.

```bash
docker exec <c> find /config -mindepth 1 -maxdepth 1 ! -user abc -printf '%u %p\n'
docker exec <c> ls /config/.cache/*.kcache        # absent = this fault
```

Each stage now strips them at the end of its build, so the fix is to rebuild. To recover a
volume already seeded from an older image, `chown -R abc:abc /config` and restart the
container — the permissions alone are not enough, because the running Plasma built its
cache objects at session start and does not retry.

A **bind** mount is immune: it masks the image's `/config` entirely and seeds nothing.
That is why this never appears on a deployment that binds a host directory.

---

## GTK apps abort with `Loader process exited early`

```
Gtk:ERROR:../gtk/gtkiconhelper.c:495:ensure_surface_for_gicon: assertion failed (error == NULL)
```

glycin cannot run its `bwrap` sandbox, usually because AppArmor confines the pod.
The image tests for this at start and logs `bwrap cannot run here; image loading is not sandboxed`.
On an image older than 3.1.1, set `GLYCIN_DISABLE_SANDBOX=i-know-the-risks` on the container.
See [GTK icon loading](image-design.md#gtk-icon-loading).

## Video caps the stream around 20fps, but the desktop is smooth

The desktop feels fine and the selkies FPS counter reaches 60, until a video plays — then
it settles near 20 and stays there. The instinct is to look at the encoder. It is not the
encoder.

Selkies encodes what changes. If the stream reports 20fps, the screen is *changing* 20
times a second, and the browser is what cannot paint faster. Confirm before touching
anything else: during playback, selkies and kwin sit in single-digit CPU, NVENC
utilisation is low, and the **Firefox parent process** burns well over 100%.

The check that settles it — the RDD process is where Firefox decodes video:

```bash
main=$(pgrep -o -f /usr/lib64/firefox/firefox)
for p in $main $(pgrep -P $main); do
  printf '%-18s dri=%s\n' "$(cat /proc/$p/comm)" "$(ls -l /proc/$p/fd | grep -c /dev/dri)"
done
nvidia-smi --query-gpu=utilization.decoder --format=csv,noheader   # 0% while playing
```

`RDD Process dri=0` during playback means every frame is decoded on the CPU. Three things
have to be true together, and any one missing produces exactly this symptom:

1. The EGL-on-X11 platform libraries are present, so Firefox gets hardware WebRender —
   [image-design.md](image-design.md#firefox-egl-on-x11-then-vaapi). Software WebRender
   disables hardware decode wholesale, whatever the prefs say.
2. `MOZ_DISABLE_RDD_SANDBOX=1`, or the RDD process cannot open `/dev/dri` at all.
3. `LIBVA_DRIVER_NAME=nvidia` and `NVD_BACKEND=direct`. Verify the driver itself with
   `vainfo`: a working setup prints `VA-API NVDEC driver [direct backend]` and lists the
   profiles, and it is worth checking first because it clears the whole lower half of the
   stack in one command.

A passing `vainfo` alongside `RDD dri=0` narrows it to 1 or 2 — the driver works and
Firefox is not reaching it.

---

## Never restart selkies to fix the desktop

`svc-selkies` runs `selkies session`, which starts the desktop session as its own child.
Restarting the service, or the container, tears down and recreates the desktop and kills every open app.

When the desktop exits on its own, selkies starts it again and keeps streaming; there is nothing to restart:

```
[selkies-session] the desktop exited with status 0; starting it again
```

---

## The window behind shows through

A window shows the one behind it, or a panel disappears.
Only the lines that change are drawn over the wrong picture, and it lasts until the window's next full redraw.
A terminal running a text UI shows it most; moving the mouse can hide it.

kwin runs nested inside selkies and hands it each frame as a GPU buffer.
kwin calls `glFlush()` first, which submits the drawing without waiting for it, and nothing tells selkies when the GPU is done: selkies offers no explicit sync protocol, and NVIDIA's driver has no implicit sync.
When selkies reads the buffer early, that part of the screen goes into the stream without the window that was being drawn.

To tell it from a decoder or network fault, take a screenshot inside the desktop with `spectacle` while the stream is wrong.
kwin draws the screenshot separately, so a correct screenshot with a wrong stream is this fault.

The image preloads `/usr/local/lib/kwin-finish.so` into kwin, which replaces that `glFlush()` with `glFinish()`.
Measured on an RTX 3070 with a terminal redrawing over a red window, switching only this on and off:

| | Frames | Showing the window behind |
|---|:---:|:---:|
| `glFlush()` | 187 | 175 |
| `glFinish()` | 219 | 1 |

The library takes itself out of `LD_PRELOAD` as it loads, so programs kwin starts do not inherit it.

## The nested dockerd takes the container's network down

Networking works for the first few seconds after start, then stops — around the time
`svc-docker` brings the inner dockerd up. Only with `/var/lib/docker` on a **persistent**
mount; without it the same image is fine, which makes the mount look like the culprit.

It is not. The mount only makes the inner dockerd's networks survive a restart, and one
of them overlaps the subnet the container itself is on.

Docker allocates bridge subnets from `172.17.0.0/16`–`172.31.0.0/16`. The inner dockerd
does that **inside this container's own network namespace**, where the container's own
address already lives — and on any ordinary Docker host that address is in the same
range. When dockerd restores a network whose subnet matches, its bridge takes the
container's gateway address and a second route for that subnet appears. Traffic leaves
by the wrong interface and the container goes dark.

Confirm it — compare what the container is on against what the inner daemon has stored:

```bash
docker inspect <container> --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} gw={{.Gateway}}{{end}}'
sudo strings /path/to/dind/network/files/local-kv.db | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}' | sort -u
```

An address in the second list that covers the address in the first is the fault. Note
that the inner default bridge at `172.17.0.0/16` is a red herring unless the container
happens to be on it; the one that bites is whichever network was created **later**,
since that is the one that drifts into a subnet already in use.

### The fix carried here

`full` writes `default-address-pools` into the inner daemon's `/etc/docker/daemon.json`,
moving its allocations to `DIND_ADDRESS_POOL` (`10.201.0.0/16` in `/24`s) — clear of the
range outer Docker hands out. Both are build args.

**Pools only apply to networks created afterwards.** A network already in the persistent
data root keeps its subnet, so an existing deployment has to recreate it (`docker
network rm` inside the DinD, or `docker compose up` for the project that owns it) or
drop `network/files/local-kv.db` to have the daemon rebuild from scratch.

Pinning the *outer* network somewhere outside `172.16/12` fixes it independently of the
image, and is the quicker move on a running deployment:

```yaml
networks:
  default:
    ipam:
      config:
        - subnet: 10.99.42.0/24
```

Keep that subnet and `DIND_ADDRESS_POOL` apart, or the fix becomes the bug.

---

## Stuck modifier key

**Symptom:** the desktop behaves as if a modifier is held.
Clicks rubber-band-select (Shift), shortcuts fire (Ctrl) or menus no-op (Alt).

**On selkies 2.3 this clears itself within about two seconds.**
While a key is down, the browser client repeats it to the server as a `kh` heartbeat every 100 ms, and the server releases any key whose heartbeat has stopped for about two seconds.
The client also sends `kr` (release every key) when the browser window gains or loses focus.
If a modifier stays held past that, switch away from the browser window and back.

`kr` releases only the keys of the connection that sends it, so sending it from a second websocket, as the selkies 2.0 workaround did, has no effect on the browser's keys.

**Check with a terminal, not the case of a letter.**
selkies 2.3 types the exact keysym the client sends and adjusts Shift to match, so a held Shift does not uppercase letters.
In Konsole, `cat -v` then Enter prints `^[OM` while Shift is held and a plain newline once it is released.

**Trigger seen on selkies 2.0:** a paste large enough to raise an application's paste confirmation dialog.
Konsole pastes on `Ctrl+Shift+V` and asks before a large one; the dialog takes focus while Shift is still down, the client drops the keyup, and before 2.3 nothing released the key on the server.

Host input devices visible inside a privileged container are a red herring.
kwin holds a `/memfd:eis keymap` fd and no `/dev/input/event*` fds
(`ls -l /proc/$(pgrep -x kwin_wayland)/fd`), so their keystrokes never enter the session.

---

## The X display number changes between base versions

**Always probe; never assume.**
The number has differed between LinuxServer releases: `:1` on some (where `:0` is
unreachable), `:0` on others (where `startwm_wayland.sh` does
`unset DISPLAY; export DISPLAY=:0`).
Both were true at different times, so a flat claim either way is a trap.

```bash
pgrep -af Xwayland                  # the ":N" it was started with is authoritative
for d in :0 :1; do DISPLAY=$d xdpyinfo >/dev/null 2>&1 && echo "$d live"; done  # xdpyinfo is absent from some bases
```

Wayland clients use `WAYLAND_DISPLAY=wayland-0` (kwin); pixelflux is `wayland-1`.

---

## Upstream patches carried here, and when to delete them

The `Dockerfile` carries two workarounds for upstream bugs.
Every other patch changes behaviour on purpose (the lock screen, clipit, kontinue) or adapts the image to a deployment (`coder`, unprivileged, NVIDIA on `k8s`).

| # | Patch | Stage | Delete when |
|---|-------|-------|-------------|
| 1 | `/clipit-startup.sh` starts `xembedsniproxy` once Xwayland and the tray watcher exist | `base` | the base's own `xembedsniproxy &` in `start_session()` survives |
| 2 | kwin runs with `kwin-finish.so` preloaded | `base` | selkies waits for a client's buffer, or kwin's nested backend waits for the GPU |

### 1. `xembedsniproxy`

`start_session()` launches `xembedsniproxy` as soon as kwin's Wayland socket exists, before Xwayland answers, and the proxy aborts with no X server.
Without it clipit's tray icon never reaches Plasma's tray.
The startup script starts the proxy only if none is running, so it is harmless once upstream's launch survives.

Check whether it can go, on a running container of the new base:

```bash
p=$(pgrep -x xembedsniproxy); ps -o args= -p $(ps -o ppid= -p "$p")
# bash /clipit-startup.sh   -> upstream's launch died; keep the patch
# bash -c start_session ... -> upstream's launch survived; the patch can go
```

### 2. `kwin-finish.so`

See [The window behind shows through](#the-window-behind-shows-through).
Two changes upstream would make it unnecessary:

- selkies offers `linux-drm-syncobj-v1` and kwin's nested backend uses it.
- `WaylandEglLayer::endFrame()` in kwin's `src/backends/wayland/wayland_egl_backend.cpp` waits for the GPU rather than calling `glFlush()`.

Check a new base by removing the `LD_PRELOAD` from the `kwin_wayland` line in `/defaults/startwm_wayland.sh` and repeating the measurement above.
The fault is intermittent, so one clean run proves nothing.

### Bumping the base pin

The `Dockerfile` pins a specific LinuxServer release rather than the rolling
`:fedora-kde` tag, because the rolling tag silently relocates the session scripts the
seds patch. Every sed is grep-guarded against the exact upstream line, so a reworked
base **fails the build** instead of shipping unpatched scripts. Bumping
`WEBTOP_BASE_IMAGE` therefore means re-verifying those guards — and re-probing the X
display number.

---

## Builds inside the desktop copy every layer

Building the image from inside the `full` desktop takes hours and dies with `no space
left on device` while `df` still reports tens of gigabytes free. Each layer costs a full
copy of the parent rootfs rather than a diff.

The cause is the **filesystem under the nested Docker's data root**, and it propagates
through two hops:

1. The desktop container's own rootfs is `overlayfs` on any host using `overlay2` or the
   containerd snapshotter.
2. `/var/lib/docker` is part of that rootfs — the writable layer — unless something is
   mounted over it. `overlay2` cannot use an `overlayfs` directory as its `upperdir`, so
   the nested `dockerd` falls back to `fuse-overlayfs`.
3. A buildx `docker-container` builder keeps its state in a **named volume**, which lives
   under `/var/lib/docker/volumes/` — back on the container's `overlayfs`.
4. BuildKit probes that directory, cannot create an overlay mount there, and selects the
   **native snapshotter**, which has no copy-on-write. Every layer becomes a physical
   copy of the parent snapshot.

Note the second hop is the one that matters. It is not that overlayfs cannot stack on
fuse-overlayfs — it is that BuildKit's state directory sits on the desktop container's
overlay rootfs, and overlay-`upperdir`-on-overlay is what the kernel refuses.

**Diagnose:**

```bash
docker info | grep 'Storage Driver'          # fuse-overlayfs => hop 2 already lost
docker buildx create --name probe --driver docker-container
docker buildx inspect --bootstrap probe
docker logs buildx_buildkit_probe0 2>&1 | grep 'auto snapshotter'
```

`using native` is the failure; `using overlayfs` is the fix. The same answer is on disk
as `runc-native` vs `runc-overlayfs` in the builder's state volume.

**Fix:** mount a directory from a real filesystem over `/var/lib/docker`, so the nested
data root is no longer on the container's overlay rootfs. Both hops clear at once — the
nested `dockerd` gets `overlay2`, and named volumes (so every builder's state) land on
that filesystem and get the overlayfs snapshotter. The commented mount in
`docker-compose.yaml` does this. Setting `data-root` in the nested
`/etc/docker/daemon.json` to a path on an already-mounted volume works equally well and
needs no change to the deployment.

Size it for the work: a full copy of the image plus BuildKit's cache, not just the image.

---

## Build environment gotchas

**A validation command in a `RUN` can leave state in the layer.** `nginx -t` is the one
that bit here: a config *test* creates `/run/nginx.pid` and empty nginx logs, root-owned,
which then ship in the image and break an unprivileged container that has no `emptyDir`
masking `/run`. Anything run as a build-time check needs its side effects deleted in the
same instruction.

**Flatpak steps need an entitlement.** `desktop`, `full` and `k8s` install flatpaks,
whose deploy step uses bwrap, so they need
`docker buildx build --allow security.insecure` against a builder created with
`--buildkitd-flags '--allow-insecure-entitlement security.insecure'`. `build.sh` handles
this. `base` and `coder` install no flatpaks and need nothing.

That last part works because **BuildKit validates entitlements per target graph, not per
Dockerfile.** A `RUN --security=insecure` in a stage that the requested `--target` does
not depend on is never solved, so it never demands the entitlement. Verified directly:

```dockerfile
# syntax=docker/dockerfile:1-labs
FROM alpine:3.20 AS base
RUN echo base
FROM base AS desktop
RUN --security=insecure echo needs-entitlement
FROM base AS coder
RUN echo coder
```

`--target coder` builds with no `--allow`; `--target desktop` fails with
`failed to load LLB: security.insecure is not allowed`. This is why keeping the flatpak
steps out of the `coder` lineage is done structurally rather than with a
conditional — a `RUN --security=insecure` whose *body* is skipped by a shell `if` would
still require the entitlement.

**The `# syntax` directive must be a `labs` channel.** `RUN --security=insecure` is a
labs-only feature; the stable frontend fails to parse it with `unknown flag: security`.
Note that `docker buildx build --check` substitutes its own stable frontend regardless of
the directive, so `--check` cannot lint a file containing `RUN --security` — strip those
flags into a scratch copy if you want to lint the rest.

**A mutable tag plus `imagePullPolicy: IfNotPresent` serves stale images.** These images
are large enough that `IfNotPresent` is tempting, but a node that has already cached
`:coder` will keep serving the **old** build under a pod that starts and reports
healthy. Re-pull on every node after a push (`crictl pull`), or use immutable
tags. This is the easiest way to conclude "my fix didn't work" when it did.

**Baked image env can differ from your compose file.** The image sets some env itself
(`SELKIES_ENCODER`, `SELKIES_AUTO_GPU`, `LIBGL_ALWAYS_SOFTWARE`, VAAPI vars); check
`docker inspect` rather than trusting the compose file alone.

---

## Container hangs at `mod-init` on a tunnelled host (MTU)

**Symptom:** the container is stuck at `[mod-init] Running Docker Modification Logic` in
its logs and the desktop never comes up.

This bites when the host routes traffic through a tunnel with a smaller MTU than
Docker's default interface MTU of 1500 — a WireGuard interface at 1420, for example.
Containers emit full-size TLS packets that exceed the tunnel and get **silently
dropped** (DF set, no working PMTUD). TCP connections *open* and then stall mid-handshake.

What makes it fatal rather than slow: `DOCKER_MODS=linuxserver/mods:universal-package-install`
runs `curl … https://ghcr.io/token?scope=…` at init, s6 **blocks the whole Wayland
session** on it, and that curl hangs forever on the TLS handshake.

**Confirm:**

```bash
docker exec <container> sh -c 'ps aux | grep curl'   # the ghcr.io token curl
ping -M do -s 1450 1.1.1.1                           # 100% loss = MTU cliff
ping -M do -s 1392 1.1.1.1                           # succeeds
```

DNS is a red herring — the connection reaches `ESTABLISHED`.

**Fix:** MSS-clamp forwarded TCP down to the tunnel path MTU (this covers TCP only;
large-packet UDP would still need a lower Docker MTU):

```bash
iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -o <tunnel-if> \
  -j TCPMSS --clamp-mss-to-pmtu
```

Make it persistent however your host manages that interface, then restart the container
so its hung mod-init reconnects.

Separately, after a host **kernel update** the Docker-in-Docker daemon can fail with
`iptables … Module ip_tables not found` — it uses iptables-*legacy* and the NAT modules
weren't autoloaded for the new kernel. `modprobe ip_tables iptable_nat`, and persist it
(e.g. `/etc/modules-load.d/`).
