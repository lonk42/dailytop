# Building

```bash
./build.sh <base|desktop|full|k8s|coder> [extra docker buildx args...]
```

The image is loaded into the local docker daemon as `$IMAGE_NAME:$TAG`. Publishing is
separate — see [releasing.md](releasing.md).

| Environment variable | Default | Effect |
|---|---|---|
| `IMAGE_NAME` | `dailytop` | image name |
| `TAG` | the target name | tag override |
| `BUILDER` | `dailytop-builder` | buildx builder name |
| `PLATFORM` | *(unset)* | `--platform` value |
| `BUILD_ARGS_FILE` | `./build.args` | Local build args — see below |

```bash
./build.sh coder
./build.sh k8s
./build.sh desktop --build-arg FLATPAKS=""
```

Every default reproduces the reference image, so no args are required. Package-list args
are space-separated, and an empty value skips the step.

## Local build args

`build.sh` reads `./build.args` if it exists and passes each line through as a
`--build-arg`. The file is gitignored; [`build.args.example`](../build.args.example) is
the template. One `NAME=value` per line, `#` comments and blank lines skipped, values
taken literally — no quoting and no shell expansion. Command-line args are appended
after the file's, so they override it.

```
FLATPAKS=
FULL_FLATPAKS=org.signal.Signal com.spotify.Client
```

This is where values that are specific to one machine go — private flatpak app IDs, an
extra package, a local base pin. Anything the reference image should carry belongs in
the Dockerfile's defaults instead.

## The flatpak entitlement

`desktop`, `full` and `k8s` install flatpaks, whose deploy step uses bwrap and therefore
needs BuildKit's `security.insecure` entitlement. `build.sh` creates a suitable
`docker-container` builder for those targets automatically and uses the default builder
for `base` and `coder`, which need none.

The `# syntax` directive must stay on the `labs` channel: `RUN --security=insecure` is a
labs-only feature and the stable frontend fails to parse it with `unknown flag:
security`.

> **Check the snapshotter before building inside a container.** If the nested Docker's
> data root is on the container's own overlay rootfs, BuildKit selects the native
> snapshotter, which full-copies the multi-GB base rootfs per layer and runs out of space
> regardless of free disk. Mounting a real filesystem over `/var/lib/docker` fixes it —
> see [builds inside the desktop copy every
> layer](troubleshooting.md#builds-inside-the-desktop-copy-every-layer).

More in [build environment gotchas](troubleshooting.md#build-environment-gotchas).

## Build args

### base

| Arg | Default | Notes |
|---|---|---|
| `WEBTOP_BASE_IMAGE` | `lscr.io/linuxserver/webtop:fedora-kde-93ed24d8-ls315` | Pinned deliberately, not rolling — see [the base pin](image-design.md#the-base-pin) |
| `BASE_PACKAGES` | *(the CLI toolkit — see the Dockerfile)* | From Fedora's repos |
| `INSTALL_VSCODE` | `true` | Needs Microsoft's repo, hence its own switch |
| `INSTALL_GCLOUD` | `true` | Needs Google's repo, hence its own switch; pulls `gcloud` and the GKE auth plugin, ~449 MB |
| `INSTALL_FREEWORLD_CODECS` | `true` | [H.264 and HEVC decoders from RPM Fusion](image-design.md#h264-and-hevc-decoding) |
| `TERRAFORM_VERSION` | `1.17.3` | Not packaged in Fedora, so a pinned download |
| `K9S_VERSION` | `0.60.0` | Not packaged in Fedora, so a pinned download |
| `OC_VERSION` | `4.22.25` | OpenShift client, from `mirror.openshift.com` |
| `ARGOCD_VERSION` | `3.6.7` | Not packaged in Fedora, so a pinned download |
| `INSTALL_CLIPIT` | `true` | [Clipboard manager, started with the session](image-design.md#clipboard-history-with-clipit) |
| `INSTALL_KONTINUE` | `true` | [Konsole session restore, started with the session](image-design.md#konsole-session-restore-with-kontinue) |
| `KONTINUE_VERSION` | `0.1.1` | Git tag of [konsole-kontinue](https://github.com/lonk42/konsole-kontinue) to install |

### desktop

| Arg | Default | Notes |
|---|---|---|
| `DESKTOP_PACKAGES` | *(empty)* | Extra packages for the desktop lineage; `flatpak` is installed regardless |
| `INSTALL_CLAUDE_DESKTOP` | `true` | [Community RPM repackaging; Anthropic ships a `.deb` only](image-design.md#claude-desktop) |
| `FLATPAKS` | `com.spotify.Client` | Empty installs none but keeps flatpak usable at runtime |
| `ENABLE_LOCK_SCREEN` | `true` | Needs an account password to be openable — [why](image-design.md#the-kde-lock-screen) |
| `INSTALL_ACCOUNT_HOOK` | `true` | [Sets `abc`/`root` passwords at start from `$USER_PASSWORD`](image-design.md#account-passwords) |
| `ENABLE_NVIDIA_FLATPAK_GL` | `true` | [Startup hook that matches the host driver](image-design.md#nvidia-flatpak-gl-extension) |

### full

| Arg | Default | Notes |
|---|---|---|
| `FULL_PACKAGES` | `sshpass irssi mutt yt-dlp` | |
| `FULL_FLATPAKS` | *(empty)* | Extra flatpaks for this target only, e.g. `org.gimp.GIMP` |
| `INSTALL_DIND` | `true` | `false` **removes** the base's `svc-docker` — [why](image-design.md#docker-in-docker) |
| `DOCKER_VERSION` | `29.10.2` | Static Docker from `download.docker.com` |
| `BUILDX_VERSION` | `0.39.1` | |
| `COMPOSE_VERSION` | `5.8.1` | |
| `DIND_ADDRESS_POOL` | `10.201.0.0/16` | [Inner bridge subnets](troubleshooting.md#the-nested-dockerd-takes-the-containers-network-down) |
| `DIND_ADDRESS_POOL_SIZE` | `24` | |
| `INSTALL_SSHD` | `true` | [Unprivileged sshd, key auth only](image-design.md#sshd) |
| `SSHD_PORT` | `2222` | |

### k8s

| Arg | Default | Notes |
|---|---|---|
| `K8S_PACKAGES` | `libva-utils plocate` | `vainfo` plus a cluster debugging convenience |

`FIREFOX_DISABLE_AV1` is a runtime environment variable, not a build arg — this stage
defaults it to `true`. [Set `false` on Ampere or newer](image-design.md#av1).

### coder

| Arg | Default | Notes |
|---|---|---|
| `CODER_PACKAGES` | *(empty)* | The rest of the variant is deliberately fixed |
| `UNPRIVILEGED` | `false` | Runs as a non-root uid with no capabilities, for clusters that forbid root containers. Makes `PUID`/`PGID` inert — [what it changes and what the deployment must supply](unprivileged.md) |
| `UNPRIVILEGED_PATHS` | *(the paths the init scripts write — see the Dockerfile)* | Made group-root and group-writable. Extending this list is the fix for a new "Permission denied" from an init script |
