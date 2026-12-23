# syntax=docker/dockerfile:1-labs
#
# dailytop -- a browser-accessible Linux desktop on LinuxServer's webtop, in five
# variants from one file. `--target base|desktop|full|k8s|coder`.
#
#   base ──> desktop ──> full          Why each stage does what it does:
#        │           └──> k8s          docs/image-design.md
#        └──> coder                    Build args: docs/building.md
#
# The `labs` syntax channel is required: `RUN --security=insecure` (the flatpak steps)
# is labs-only and the stable frontend rejects it.
#
# Every sed here is grep-guarded. A guard failure means the base changed -- revalidate
# the patch or delete it; do not loosen the guard. See docs/image-design.md#conventions.

# Pinned, not rolling: the rolling tag relocates the session scripts these seds patch.
# docs/image-design.md#the-base-pin
ARG WEBTOP_BASE_IMAGE=lscr.io/linuxserver/webtop:fedora-kde-93ed24d8-ls315


# =============================================================================
#  base -- upstream fixes, core packages, optional VS Code
# =============================================================================
FROM ${WEBTOP_BASE_IMAGE} AS base

# Packages from Fedora's own repos. Space-separated; empty skips the step.
ARG BASE_PACKAGES="vim git tmux htop rsync net-tools iproute firefox chromium sqlite \
sshfs telnet spectacle unzip npm awscli2 dos2unix dejavu-fonts-all ripgrep figlet \
kolourpaint ImageMagick strace gh jq yq bind-utils iputils wget helm kubectl \
azure-cli opentofu kustomize rclone restic s3cmd yakuake python3-dbus libadwaita uv"
# Own switches because these need vendor repos, not Fedora's.
ARG INSTALL_VSCODE=true
ARG INSTALL_GCLOUD=true

RUN if [ "${INSTALL_VSCODE}" = "true" ]; then \
		rpm --import https://packages.microsoft.com/keys/microsoft.asc && \
		printf '%s\n' \
			'[code]' \
			'name=Visual Studio Code' \
			'baseurl=https://packages.microsoft.com/yumrepos/vscode' \
			'enabled=1' \
			'autorefresh=1' \
			'type=rpm-md' \
			'gpgcheck=1' \
			'gpgkey=https://packages.microsoft.com/keys/microsoft.asc' \
			> /etc/yum.repos.d/vscode.repo && \
		dnf install -y dnf-plugins-core && \
		dnf makecache && \
		dnf install -y code; \
	fi && \
	if [ "${INSTALL_GCLOUD}" = "true" ]; then \
		printf '%s\n' \
			'[google-cloud-cli]' \
			'name=Google Cloud CLI' \
			"baseurl=https://packages.cloud.google.com/yum/repos/cloud-sdk-el9-\$basearch" \
			'enabled=1' \
			'gpgcheck=1' \
			'repo_gpgcheck=0' \
			'gpgkey=https://packages.cloud.google.com/yum/doc/rpm-package-key.gpg' \
			'excludepkgs=kubectl' \
			> /etc/yum.repos.d/google-cloud-cli.repo && \
		dnf install -y google-cloud-cli google-cloud-cli-gke-gcloud-auth-plugin; \
	fi && \
	if [ -n "${BASE_PACKAGES}" ]; then dnf install -y ${BASE_PACKAGES}; fi && \
	dnf clean all

# Fedora's own libavcodec has no H.264 or HEVC decoder, so Firefox would decode both on the
# CPU even with a GPU. From RPM Fusion, which the base enables.
# docs/image-design.md#h264-and-hevc-decoding
ARG INSTALL_FREEWORLD_CODECS=true
RUN if [ "${INSTALL_FREEWORLD_CODECS}" = "true" ]; then \
		dnf install -y libavcodec-freeworld && dnf clean all && \
		ffmpeg -hide_banner -decoders 2>/dev/null | grep -q ' h264 '; \
	fi

# Terraform, k9s, oc and argocd: not packaged in Fedora, so pinned downloads. curl/on-demand
# unzip so this survives `--build-arg BASE_PACKAGES=""`. docs/image-design.md#terraform-and-k9s-use-curl-not-wget
ARG TERRAFORM_VERSION=1.17.3
ARG K9S_VERSION=0.60.0
ARG OC_VERSION=4.22.25
ARG ARGOCD_VERSION=3.6.7
ARG TARGETARCH
RUN ARCH="${TARGETARCH:-amd64}" && \
	case "${ARCH}" in amd64) OC_ARCH=x86_64 ;; *) OC_ARCH="${ARCH}" ;; esac && \
	if ! command -v unzip >/dev/null; then dnf install -y unzip && dnf clean all; fi && \
	curl -fsSL "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${ARCH}.zip" \
		-o /tmp/terraform.zip && \
	unzip -q /tmp/terraform.zip -d /usr/local/bin && \
	rm -f /tmp/terraform.zip /usr/local/bin/LICENSE.txt && \
	curl -fsSL "https://github.com/derailed/k9s/releases/download/v${K9S_VERSION}/k9s_Linux_${ARCH}.tar.gz" \
		-o /tmp/k9s.tar.gz && \
	tar -xzf /tmp/k9s.tar.gz -C /usr/local/bin k9s && \
	rm -f /tmp/k9s.tar.gz && \
	curl -fsSL "https://mirror.openshift.com/pub/openshift-v4/${OC_ARCH}/clients/ocp/${OC_VERSION}/openshift-client-linux.tar.gz" \
		-o /tmp/oc.tar.gz && \
	tar -xzf /tmp/oc.tar.gz -C /usr/local/bin oc && \
	rm -f /tmp/oc.tar.gz && \
	curl -fsSL "https://github.com/argoproj/argo-cd/releases/download/v${ARGOCD_VERSION}/argocd-linux-${ARCH}" \
		-o /usr/local/bin/argocd && \
	chmod 0755 /usr/local/bin/argocd && \
	terraform version >/dev/null && \
	test -x /usr/local/bin/k9s && \
	oc version --client >/dev/null && \
	argocd version --client >/dev/null

# Trust CA certificates mounted at $CA_CERT_DIR. Runs 00- because everything that talks
# to the network is downstream of it. Always exits 0 -- a failing cont-init script takes
# the container down with it. Rationale and behaviour: certs/README.md
RUN mkdir -p /custom-cont-init.d
RUN cat > /custom-cont-init.d/00-ca-certs.sh <<'EOF'
#!/bin/bash
# Read a container env var, falling back to the s6 envdir -- the authoritative copy.
cenv() {
  local v="${!1}"
  if [ -z "${v}" ] && [ -r "/run/s6/container_environment/$1" ]; then
    v=$(cat "/run/s6/container_environment/$1")
  fi
  printf '%s' "${v:-$2}"
}

CERT_DIR="$(cenv CA_CERT_DIR /certs)"
PRIVATE_REGISTRY="$(cenv PRIVATE_REGISTRY '')"
ANCHORS=/etc/pki/ca-trust/source/anchors
PREFIX=dailytop-

shopt -s nullglob globstar

# Revoke whatever a previous start installed.
stale=("${ANCHORS}/${PREFIX}"*)
if [ ${#stale[@]} -gt 0 ]; then
  rm -f "${stale[@]}"
fi

# ** recurses but skips dot-prefixed names, so a volume's ..data is not double-counted.
certs=("${CERT_DIR}"/**/*.crt "${CERT_DIR}"/**/*.pem)

if [ ${#certs[@]} -eq 0 ]; then
  if [ -d "${CERT_DIR}" ]; then
    echo "[custom-init] no CA certificates in ${CERT_DIR}"
  fi
  # Re-extract only if the removal above actually took something out.
  if [ ${#stale[@]} -gt 0 ]; then
    update-ca-trust extract || true
    echo "[custom-init] removed ${#stale[@]} previously trusted CA certificate(s)"
  fi
  exit 0
fi

# Anchor names carry the relative path, so two subdirectories may share a basename.
for c in "${certs[@]}"; do
  rel="${c#"${CERT_DIR}"/}"
  install -m 0644 "${c}" "${ANCHORS}/${PREFIX}${rel//\//-}" || \
    echo "[custom-init] WARNING: could not install ${c}" >&2
done

if update-ca-trust extract; then
  echo "[custom-init] trusted ${#certs[@]} CA certificate(s) from ${CERT_DIR}"
else
  echo "[custom-init] WARNING: update-ca-trust failed; mounted CAs are NOT trusted" >&2
  exit 0
fi

# The inner DinD daemon reads /etc/docker/certs.d/<host>/, not the system trust store.
if [ -n "${PRIVATE_REGISTRY}" ] && [ -d /etc/docker ]; then
  d="/etc/docker/certs.d/${PRIVATE_REGISTRY}"
  rm -rf "${d}"
  mkdir -p "${d}"
  i=0
  for c in "${certs[@]}"; do
    cp "${c}" "${d}/${PREFIX}$((i++)).crt"
  done
  echo "[custom-init] wired ${#certs[@]} CA certificate(s) into ${d}"
fi

exit 0
EOF
RUN chmod 0755 /custom-cont-init.d/00-ca-certs.sh && \
	bash -n /custom-cont-init.d/00-ca-certs.sh

# A fresh named volume is seeded with the image's own dotfiles, owned by the uid abc was built
# with; PUID moves abc and leaves them behind.
RUN cat > /custom-cont-init.d/07-config-owner.sh <<'EOF'
#!/bin/bash
[ "$(id -u)" = "0" ] && [ "$(id -u abc)" != "BUILD_UID" ] || exit 0
find /config -maxdepth 1 -type f -user BUILD_UID -exec chown -h abc:abc {} +
EOF
RUN sed -i "s/BUILD_UID/$(id -u abc)/g" /custom-cont-init.d/07-config-owner.sh && \
	grep -q "$(id -u abc)" /custom-cont-init.d/07-config-owner.sh && \
	chmod 0755 /custom-cont-init.d/07-config-owner.sh && \
	bash -n /custom-cont-init.d/07-config-owner.sh

# glycin sandboxes every icon it loads with bwrap, and misreads the error AppArmor causes as a
# working sandbox: a GTK 3 app then aborts on its first icon. docs/image-design.md#gtk-icon-loading
RUN cat > /custom-cont-init.d/08-glycin-sandbox.sh <<'EOF'
#!/bin/bash
VAR=/run/s6/container_environment/GLYCIN_DISABLE_SANDBOX
[ -e "${VAR}" ] && exit 0
/command/s6-setuidgid abc bwrap --unshare-all --die-with-parent --ro-bind /usr /usr \
  --symlink /usr/lib64 /lib64 --dev /dev /usr/bin/true 2>/dev/null && exit 0
printf 'i-know-the-risks' > "${VAR}"
echo "[custom-init] bwrap cannot run here; image loading is not sandboxed"
EOF
RUN chmod 0755 /custom-cont-init.d/08-glycin-sandbox.sh && \
	bash -n /custom-cont-init.d/08-glycin-sandbox.sh && \
	grep -qa GLYCIN_DISABLE_SANDBOX /usr/lib64/libglycin-2.so.0

# Declared for discoverability in `docker inspect`; the script defaults to it anyway.
ENV CA_CERT_DIR=/certs

# clipit is a clipboard manager; nothing in this session reads /etc/xdg/autostart, so its
# packaged autostart entry never fires. docs/image-design.md#clipboard-history-with-clipit
ARG INSTALL_CLIPIT=true

RUN if [ "${INSTALL_CLIPIT}" = "true" ]; then dnf install -y clipit && dnf clean all; fi

# Backgrounded from startwm's start_session() below, the only place the session bus,
# DISPLAY and WAYLAND_DISPLAY are all set. docs/image-design.md#clipboard-history-with-clipit
RUN cat > /clipit-startup.sh <<'EOF'
#!/bin/bash
[ "${CLIPIT_AUTOSTART:-true}" = "true" ] || { echo "[clipit-startup] disabled via CLIPIT_AUTOSTART"; exit 0; }
command -v clipit >/dev/null 2>&1 || exit 0
# clipit reads the clipboard through Xwayland, so wait for the X server, not the compositor.
for _ in $(seq 1 60); do
  xdotool getdisplaygeometry >/dev/null 2>&1 && break
  sleep 1
done
# Plasma renders only StatusNotifierItems, and clipit's tray icon is XEmbed. The base starts
# the proxy before Xwayland is up, where it aborts; start it once X and the watcher exist.
{
  for _ in $(seq 1 60); do
    if dbus-send --session --print-reply --dest=org.freedesktop.DBus \
         /org/freedesktop/DBus org.freedesktop.DBus.GetNameOwner \
         string:org.kde.StatusNotifierWatcher >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  pgrep -x xembedsniproxy >/dev/null 2>&1 || xembedsniproxy
} &
exec env GDK_BACKEND=x11 clipit
EOF

RUN if [ "${INSTALL_CLIPIT}" = "true" ]; then \
		chmod 0755 /clipit-startup.sh && \
		bash -n /clipit-startup.sh && \
		[ "$(grep -c '^  plasmashell &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		! grep -q 'clipit-startup' /defaults/startwm_wayland.sh && \
		sed -i 's|^\( *\)plasmashell &$|\1bash /clipit-startup.sh \&\n\1plasmashell \&|' \
			/defaults/startwm_wayland.sh && \
		[ "$(grep -c '^  bash /clipit-startup.sh &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		bash -n /defaults/startwm_wayland.sh; \
	else \
		rm -f /clipit-startup.sh; \
	fi

# kontinue brings Konsole's tabs, splits and scrollback back after a restart; nothing
# else in this session outlives one. docs/image-design.md#konsole-session-restore-with-kontinue
ARG INSTALL_KONTINUE=true
ARG KONTINUE_VERSION=0.1.1

# --no-deps: the bindings come from Fedora, where they are built; from PyPI they are not
# wheels and would need the dbus, glib, girepository and cairo headers.
# /usr/bin/python3 by path: `python3` is selkies' virtualenv, which is first on PATH.
RUN if [ "${INSTALL_KONTINUE}" = "true" ]; then \
		dnf install -y python3-pip python3-dbus python3-gobject && \
		dnf clean all && \
		/usr/bin/python3 -m pip install --no-cache-dir --no-deps \
			"konsole-kontinue @ https://github.com/lonk42/konsole-kontinue/archive/refs/tags/${KONTINUE_VERSION}.tar.gz" && \
		/usr/bin/python3 -c 'from kontinue import watch' && \
		kontinue --help > /dev/null; \
	fi

# kontinue can only save scrollback Konsole has written to a file, which is the unlimited
# setting; Konsole's compiled-in default keeps 1000 lines in memory and none on disk.
RUN mkdir -p /usr/share/konsole
RUN cat > /usr/share/konsole/dailytop.profile <<'EOF'
[General]
Name=dailytop
Parent=FALLBACK/

[Scrolling]
HistoryMode=2
EOF

# Konsole resolves the profile from XDG_DATA_DIRS and the default name from XDG_CONFIG_DIRS,
# so a user profile in /config still wins.
RUN if [ "${INSTALL_KONTINUE}" = "true" ]; then \
		grep -q '^\[FileLocation\]$' /etc/xdg/konsolerc && \
		! grep -q 'DefaultProfile' /etc/xdg/konsolerc && \
		printf '\n[Desktop Entry]\nDefaultProfile=dailytop.profile\n' >> /etc/xdg/konsolerc && \
		grep -q '^DefaultProfile=dailytop.profile$' /etc/xdg/konsolerc; \
	else \
		rm -f /usr/share/konsole/dailytop.profile; \
	fi

# Backgrounded from startwm's start_session() below, as clipit is. start_session() also runs
# ~/.config/autostart, so a user's own `kontinue install` entry wins rather than run twice.
RUN cat > /kontinue-startup.sh <<'EOF'
#!/bin/bash
[ "${KONTINUE_AUTOSTART:-true}" = "true" ] || { echo "[kontinue-startup] disabled via KONTINUE_AUTOSTART"; exit 0; }
command -v kontinue >/dev/null 2>&1 || exit 0
# Two watchers would truncate and write the same log and both restore into one Konsole.
if [ -f "${XDG_CONFIG_HOME:-${HOME}/.config}/autostart/kontinue-watch.desktop" ]; then
  echo "[kontinue-startup] user autostart entry present; leaving the watcher to it"
  exit 0
fi
# The whole session is redirected to /dev/null, and the watcher's log is the only
# account of what it saved or restored.
STATE="${XDG_STATE_HOME:-${HOME}/.local/state}/kontinue"
mkdir -p "${STATE}"
exec kontinue watch --interval "${KONTINUE_INTERVAL:-45}" > "${STATE}/watch.log" 2>&1
EOF

RUN if [ "${INSTALL_KONTINUE}" = "true" ]; then \
		chmod 0755 /kontinue-startup.sh && \
		bash -n /kontinue-startup.sh && \
		[ "$(grep -c '^  plasmashell &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		! grep -q 'kontinue-startup' /defaults/startwm_wayland.sh && \
		sed -i 's|^\( *\)plasmashell &$|\1bash /kontinue-startup.sh \&\n\1plasmashell \&|' \
			/defaults/startwm_wayland.sh && \
		[ "$(grep -c '^  bash /kontinue-startup.sh &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		bash -n /defaults/startwm_wayland.sh; \
	else \
		rm -f /kontinue-startup.sh; \
	fi

# Nested kwin hands selkies a buffer the GPU is still drawing, and the stream then shows the
# window behind. Wait for the GPU instead. docs/troubleshooting.md#the-window-behind-shows-through
RUN cat > /tmp/kwin-finish.c <<'EOF'
#include <stdlib.h>
#include <string.h>
#define SELF "/usr/local/lib/kwin-finish.so"
extern void (*epoxy_glFinish)(void);
static void finish(void) { epoxy_glFinish(); }
/* libepoxy calls GL through one pointer per function; this one takes the place of its own. */
void (*epoxy_glFlush)(void) = finish;
/* Drop out of LD_PRELOAD, so nothing kwin starts inherits this. */
__attribute__((constructor)) static void leave_env(void) {
  const char *v = getenv("LD_PRELOAD");
  size_t n = strlen(SELF);
  if (!v || strncmp(v, SELF, n)) return;
  if (v[n] == ':') setenv("LD_PRELOAD", v + n + 1, 1);
  else if (!v[n]) unsetenv("LD_PRELOAD");
}
EOF
RUN gcc -shared -fPIC -O2 -Wall -Werror -o /usr/local/lib/kwin-finish.so /tmp/kwin-finish.c -l:libepoxy.so.0 && \
	rm -f /tmp/kwin-finish.c && \
	LD_DEBUG=bindings LD_PRELOAD=/usr/local/lib/kwin-finish.so:/usr/lib64/libkwin.so.6 /usr/bin/true 2>&1 | \
		grep 'libkwin.*to /usr/local/lib/kwin-finish.so.*epoxy_glFlush' > /dev/null && \
	[ "$(grep -c '^  WAYLAND_DISPLAY=wayland-1 kwin_wayland --no-lockscreen --xwayland &$' /defaults/startwm_wayland.sh)" = "1" ] && \
	sed -i 's|^  WAYLAND_DISPLAY=wayland-1 kwin_wayland |  WAYLAND_DISPLAY=wayland-1 LD_PRELOAD="/usr/local/lib/kwin-finish.so${LD_PRELOAD:+:${LD_PRELOAD}}" kwin_wayland |' \
		/defaults/startwm_wayland.sh && \
	[ "$(grep -c 'LD_PRELOAD="/usr/local/lib/kwin-finish.so.*kwin_wayland --no-lockscreen --xwayland &$' /defaults/startwm_wayland.sh)" = "1" ] && \
	bash -n /defaults/startwm_wayland.sh


# =============================================================================
#  desktop -- lock screen, flatpak machinery, flatpak apps
# =============================================================================
# Shared parent of `full` and `k8s`: what a human-facing desktop wants and a headless
# workspace agent does not.
FROM base AS desktop

# Empty by default; `flatpak` is installed unconditionally alongside it below.
ARG DESKTOP_PACKAGES=""
# Own switch because it needs a third-party repo: Anthropic publishes the Linux app as a
# .deb only, so a Fedora base needs the community repackaging of it.
# docs/image-design.md#claude-desktop
ARG INSTALL_CLAUDE_DESKTOP=true
# Application IDs, space-separated. Empty still leaves flatpak usable at runtime.
ARG FLATPAKS="com.spotify.Client"
# Restore KDE's screen locker and lock once at session start.
ARG ENABLE_LOCK_SCREEN=true
# Sets abc/root passwords at start from $USER_PASSWORD; the lock screen needs one to open.
# Named to avoid BuildKit's SecretsUsedInArgOrEnv lint -- no password is ever a build arg.
ARG INSTALL_ACCOUNT_HOOK=true
# Startup hook matching the extension to the host driver; needs the NVIDIA runtime.
ARG ENABLE_NVIDIA_FLATPAK_GL=true

RUN if [ "${INSTALL_CLAUDE_DESKTOP}" = "true" ]; then \
		dnf install -y dnf-plugins-core && \
		curl -fsSL https://pkg.claude-desktop-debian.dev/rpm/claude-desktop-unofficial.repo \
			-o /etc/yum.repos.d/claude-desktop-unofficial.repo && \
		dnf -y makecache && \
		dnf install -y claude-desktop-unofficial; \
	fi && \
	dnf install -y flatpak ${DESKTOP_PACKAGES} && \
	flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo && \
	dnf clean all

# Baked as container-wide env because the session is not a login shell, so profile.d
# never runs and flatpak apps never reach the KDE menu. Order matches profile.d's own.
# docs/image-design.md#flatpak-apps-in-the-kde-menu
ENV XDG_DATA_DIRS=/config/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/local/share:/usr/share

# The NVIDIA runtime's overmount on /proc/driver/nvidia/params breaks bwrap, so every
# `flatpak run` fails. Unmounting restores it; no-op without the runtime.
# docs/image-design.md#nvidia-proc-overmount-breaks-flatpak
RUN mkdir -p /custom-cont-init.d
RUN cat > /custom-cont-init.d/02-nvidia-proc-unmount.sh <<'EOF'
#!/bin/bash
if grep -q ' /proc/driver/nvidia/params ' /proc/self/mountinfo 2>/dev/null; then
  if umount /proc/driver/nvidia/params 2>/dev/null; then
    echo "[custom-init] unmounted nvidia params overmount (flatpak/bwrap proc fix)"
  else
    echo "[custom-init] WARNING: failed to unmount nvidia params overmount; flatpaks may fail" >&2
  fi
fi
EOF

# The extension ref encodes the host driver version exactly, so it is resolved at
# startup rather than baked -- one image runs on any host. Must follow 02-, whose
# unmount its apply_extra step needs. docs/image-design.md#nvidia-flatpak-gl-extension
RUN cat > /custom-cont-init.d/03-nvidia-flatpak-gl.sh <<'EOF'
#!/bin/bash
command -v nvidia-smi >/dev/null 2>&1 || exit 0
DRIVER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | tr -d '[:space:]')
if [ -z "${DRIVER}" ]; then
  echo "[custom-init] nvidia-smi present but no driver version; skipping flatpak GL ext" >&2
  exit 0
fi
REF="org.freedesktop.Platform.GL.nvidia-${DRIVER//./-}"
if flatpak --system info "${REF}" >/dev/null 2>&1; then
  echo "[custom-init] nvidia flatpak GL ext ${REF} already present"
  exit 0
fi
echo "[custom-init] installing nvidia flatpak GL ext ${REF} (host driver ${DRIVER})"
if flatpak --system install -y --noninteractive flathub "${REF}"; then
  echo "[custom-init] installed ${REF}"
else
  echo "[custom-init] WARNING: could not install ${REF}; flatpak GPU apps will have broken acceleration" >&2
fi
EOF

# Firefox leaves VAAPI off for NVIDIA. FIREFOX_DISABLE_AV1 forces VP9 for cards with no AV1
# decode block.
# docs/image-design.md#firefox-egl-on-x11-then-vaapi
RUN cat > /custom-cont-init.d/09-firefox-vaapi.sh <<'EOF'
#!/bin/bash
PREFS=/usr/lib64/firefox/browser/defaults/preferences/vaapi.js
command -v nvidia-smi >/dev/null 2>&1 || { rm -f "${PREFS}"; exit 0; }
[ -d /usr/lib64/firefox ] || exit 0
mkdir -p "$(dirname "${PREFS}")"
{
  echo 'pref("media.ffmpeg.vaapi.enabled", true);'
  echo 'pref("media.hardware-video-decoding.force-enabled", true);'
  echo 'pref("media.rdd-ffmpeg.enabled", true);'
  [ "${FIREFOX_DISABLE_AV1:-false}" = "true" ] && echo 'pref("media.av1.enabled", false);'
} > "${PREFS}"
echo "[custom-init] wrote Firefox VAAPI prefs (AV1 disabled: ${FIREFOX_DISABLE_AV1:-false})"
# The decoder runs in the RDD process, whose sandbox blocks /dev/dri outright.
[ -n "${MOZ_DISABLE_RDD_SANDBOX}" ] || \
  echo "[custom-init] WARNING: MOZ_DISABLE_RDD_SANDBOX unset; the RDD process cannot open /dev/dri and decode stays on the CPU" >&2
EOF

# The runtime injects the GBM backend into the host's libdir; Fedora's libgbm only searches
# /usr/lib64/gbm. selkies points its own session at it through GBM_BACKENDS_PATH, which
# nothing started outside that session (sshd, exec) inherits.
# docs/image-design.md#nvidia-libraries-land-in-the-wrong-libdir
RUN cat > /custom-cont-init.d/06-nvidia-gbm-link.sh <<'EOF'
#!/bin/bash
ALLOC=$(find /usr/lib /usr/lib64 -name 'libnvidia-allocator.so.1' 2>/dev/null | head -1)
if [ -z "${ALLOC}" ]; then
  echo "[custom-init] libnvidia-allocator not found; GPU GBM unavailable"
  exit 0
fi
mkdir -p /usr/lib64/gbm
ln -sf "${ALLOC}" /usr/lib64/gbm/nvidia-drm_gbm.so
echo "[custom-init] linked nvidia GBM backend -> ${ALLOC}"
EOF

# Passwords are applied at container start, never baked into a layer. The heredoc
# delimiter is QUOTED so ${USER_PASSWORD} stays literal and expands at runtime.
RUN cat > /custom-cont-init.d/01-set-passwords.sh <<'EOF'
#!/bin/bash
# Runs 01- so the accounts are usable for the rest of init.
if [ -z "${USER_PASSWORD}" ]; then
  echo "[custom-init] USER_PASSWORD unset; leaving account passwords unchanged"
  exit 0
fi
# chpasswd needs root, which an unprivileged container does not have.
if [ "$(id -u)" != "0" ]; then
  echo "[custom-init] WARNING: not root; USER_PASSWORD cannot be applied" >&2
  exit 0
fi
echo "abc:${USER_PASSWORD}"  | chpasswd
echo "root:${USER_PASSWORD}" | chpasswd
echo "[custom-init] set abc/root passwords from USER_PASSWORD"
EOF

RUN if [ "${INSTALL_ACCOUNT_HOOK}" = "true" ]; then \
		chmod 0755 /custom-cont-init.d/01-set-passwords.sh && \
		bash -n /custom-cont-init.d/01-set-passwords.sh; \
	else \
		rm -f /custom-cont-init.d/01-set-passwords.sh; \
	fi

# Locking at session start has no ordinary path here -- no plasma-session, no logind --
# so this helper drives the ScreenSaver DBus service from inside the session bus. It is
# backgrounded from startwm's start_session() below, which is the only place
# DBUS_SESSION_BUS_ADDRESS is set. Needs an account password to be openable.
# docs/image-design.md#the-kde-lock-screen
RUN cat > /lock-on-startup.sh <<'EOF'
#!/bin/bash
[ "${LOCK_ON_STARTUP:-true}" = "true" ] || { echo "[lock-on-startup] disabled via LOCK_ON_STARTUP"; exit 0; }
# Wait for kwin's screen-locker service to register on the session bus, then lock.
for _ in $(seq 1 60); do
  if dbus-send --session --print-reply --dest=org.freedesktop.DBus \
       /org/freedesktop/DBus org.freedesktop.DBus.GetNameOwner \
       string:org.freedesktop.ScreenSaver >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
sleep 1
dbus-send --session --type=method_call --dest=org.freedesktop.ScreenSaver \
  /ScreenSaver org.freedesktop.ScreenSaver.Lock
EOF

# Activate or discard the scripts above, per the ARGs. Dropping --no-lockscreen is what
# makes kwin register the ScreenSaver service at all.
RUN chmod 0755 /custom-cont-init.d/02-nvidia-proc-unmount.sh \
		/custom-cont-init.d/06-nvidia-gbm-link.sh /custom-cont-init.d/09-firefox-vaapi.sh && \
	bash -n /custom-cont-init.d/02-nvidia-proc-unmount.sh && \
	bash -n /custom-cont-init.d/06-nvidia-gbm-link.sh && \
	bash -n /custom-cont-init.d/09-firefox-vaapi.sh && \
	if [ "${ENABLE_NVIDIA_FLATPAK_GL}" = "true" ]; then \
		chmod 0755 /custom-cont-init.d/03-nvidia-flatpak-gl.sh && \
		bash -n /custom-cont-init.d/03-nvidia-flatpak-gl.sh; \
	else \
		rm -f /custom-cont-init.d/03-nvidia-flatpak-gl.sh; \
	fi && \
	if [ "${ENABLE_LOCK_SCREEN}" = "true" ]; then \
		chmod 0755 /lock-on-startup.sh && \
		bash -n /lock-on-startup.sh && \
		[ "$(grep -c 'kwin_wayland --no-lockscreen --xwayland &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		sed -i 's/kwin_wayland --no-lockscreen --xwayland/kwin_wayland --xwayland/' /defaults/startwm_wayland.sh && \
		[ "$(grep -c '^  plasmashell &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		sed -i 's|^\( *\)plasmashell &$|\1bash /lock-on-startup.sh \&\n\1plasmashell \&|' /defaults/startwm_wayland.sh && \
		[ "$(grep -c '^  bash /lock-on-startup.sh &$' /defaults/startwm_wayland.sh)" = "1" ] && \
		bash -n /defaults/startwm_wayland.sh; \
	else \
		rm -f /lock-on-startup.sh; \
	fi

# Needs the security.insecure entitlement: flatpak's deploy step uses bwrap. The NVIDIA
# GL extension is not installed here -- see 03- above.
RUN --security=insecure \
	if [ -n "${FLATPAKS}" ]; then \
		for app in ${FLATPAKS}; do \
			flatpak install -y --noninteractive flathub "${app}" || exit 1; \
		done && \
		find /var/lib/flatpak/repo/tmp -mindepth 1 -delete; \
	fi

# /config is a runtime volume; drop root-owned build droppings a fresh volume inherits.
RUN find /config -mindepth 1 -maxdepth 1 ! -user abc -exec rm -rf {} +


# =============================================================================
#  full -- dev toolchain, Docker-in-Docker, sshd
# =============================================================================
FROM desktop AS full

ARG FULL_PACKAGES="sshpass irssi mutt yt-dlp"
ARG FULL_FLATPAKS=""
ARG INSTALL_DIND=true
ARG INSTALL_SSHD=true
ARG SSHD_PORT=2222
# The nested dockerd allocates bridge subnets inside this container's OWN netns, so its
# stock 172.17-172.31 pool can land on the subnet the container itself sits on and shadow
# its gateway. docs/troubleshooting.md#the-nested-dockerd-takes-the-containers-network-down
ARG DIND_ADDRESS_POOL=10.201.0.0/16
ARG DIND_ADDRESS_POOL_SIZE=24
# Runtime: a registry host[:port] served by a private CA, wired into the inner DinD's
# certs.d by 00-ca-certs.sh. See certs/README.md.
ENV PRIVATE_REGISTRY=""

RUN if [ -n "${FULL_PACKAGES}" ]; then dnf install -y ${FULL_PACKAGES}; fi && dnf clean all

# Static docker, buildx and compose, pinned: upstream's svc-docker fetches the latest at
# every container start unless dockerd is already on PATH. INSTALL_DIND=false removes the
# service instead. docs/image-design.md#docker-in-docker
ARG DOCKER_VERSION=29.10.2
ARG BUILDX_VERSION=0.39.1
ARG COMPOSE_VERSION=5.8.1
ARG TARGETARCH
RUN if [ "${INSTALL_DIND}" = "true" ]; then \
		grep -q '^if ! command -v dockerd > /dev/null; then$' /etc/s6-overlay/s6-rc.d/svc-docker/run && \
		case "${TARGETARCH:-amd64}" in amd64) UARCH=x86_64 ;; arm64) UARCH=aarch64 ;; esac && \
		curl -fsSL "https://download.docker.com/linux/static/stable/${UARCH}/docker-${DOCKER_VERSION}.tgz" \
			| tar -xzf - -C /usr/local/bin --strip-components=1 && \
		mkdir -p /usr/local/lib/docker/cli-plugins && \
		curl -fsSL -o /usr/local/lib/docker/cli-plugins/docker-buildx \
			"https://github.com/docker/buildx/releases/download/v${BUILDX_VERSION}/buildx-v${BUILDX_VERSION}.linux-${TARGETARCH:-amd64}" && \
		curl -fsSL -o /usr/local/lib/docker/cli-plugins/docker-compose \
			"https://github.com/docker/compose/releases/download/v${COMPOSE_VERSION}/docker-compose-linux-${UARCH}" && \
		chmod 0755 /usr/local/lib/docker/cli-plugins/docker-buildx /usr/local/lib/docker/cli-plugins/docker-compose && \
		dockerd --version | grep -qF "${DOCKER_VERSION}" && \
		runc --version >/dev/null && containerd --version >/dev/null && test -x /usr/local/bin/docker-init && \
		docker buildx version | grep -qF "v${BUILDX_VERSION}" && \
		docker compose version | grep -qF "v${COMPOSE_VERSION}" && \
		mkdir -p /etc/docker && \
		printf '{"features": {"containerd-snapshotter": false}, "default-address-pools": [{"base": "%s", "size": %s}]}\n' \
			"${DIND_ADDRESS_POOL}" "${DIND_ADDRESS_POOL_SIZE}" > /etc/docker/daemon.json && \
		python3 -c 'import json,sys; d=json.load(open("/etc/docker/daemon.json")); sys.exit(0 if d["default-address-pools"][0]["base"] else 1)'; \
	else \
		rm -f /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker && \
		test ! -e /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker; \
	fi

# Unprivileged sshd (as abc), hence key-only auth. Parks rather than exits on bad
# config -- an s6 longrun that exits restart-loops forever.
# docs/image-design.md#sshd
RUN cat > /defaults/svc-sshd-run <<'EOF'
#!/command/with-contenv bash
CONF="${SSHD_CONFIG:-/defaults/sshd_config}"

park() {
  echo "[svc-sshd] $1" >&2
  echo "[svc-sshd] parking; exiting here would s6 restart-loop this service" >&2
  exec sleep infinity
}

[ -f "$CONF" ] || park "sshd config $CONF not found -- not starting sshd"

install -d -o abc -g abc -m 0700 /config/.ssh /config/.ssh/host_keys
for t in ed25519 rsa; do
  key="/config/.ssh/host_keys/ssh_host_${t}_key"
  [ -f "$key" ] || s6-setuidgid abc ssh-keygen -q -t "$t" -N '' -f "$key" \
    || park "could not generate $t host key"
done

echo "[svc-sshd] starting sshd with $CONF"
exec s6-setuidgid abc /usr/sbin/sshd -D -e -f "$CONF"
EOF

RUN if [ "${INSTALL_SSHD}" = "true" ]; then \
		dnf install -y openssh-server && dnf clean all && \
		printf '%s\n' \
			"Port ${SSHD_PORT}" \
			'HostKey /config/.ssh/host_keys/ssh_host_ed25519_key' \
			'HostKey /config/.ssh/host_keys/ssh_host_rsa_key' \
			'PidFile none' \
			'UsePAM no' \
			'PasswordAuthentication no' \
			'PermitRootLogin no' \
			'AuthorizedKeysFile /config/.ssh/authorized_keys' \
			'Subsystem sftp internal-sftp' \
			> /defaults/sshd_config && \
		mkdir -p /etc/s6-overlay/s6-rc.d/svc-sshd/dependencies.d && \
		echo longrun > /etc/s6-overlay/s6-rc.d/svc-sshd/type && \
		touch /etc/s6-overlay/s6-rc.d/svc-sshd/dependencies.d/init-services && \
		cp /defaults/svc-sshd-run /etc/s6-overlay/s6-rc.d/svc-sshd/run && \
		chmod +x /etc/s6-overlay/s6-rc.d/svc-sshd/run && \
		bash -n /etc/s6-overlay/s6-rc.d/svc-sshd/run && \
		touch /etc/s6-overlay/s6-rc.d/user/contents.d/svc-sshd; \
	fi && \
	rm -f /defaults/svc-sshd-run

RUN --security=insecure \
	if [ -n "${FULL_FLATPAKS}" ]; then \
		for app in ${FULL_FLATPAKS}; do \
			flatpak install -y --noninteractive flathub "${app}" || exit 1; \
		done && \
		find /var/lib/flatpak/repo/tmp -mindepth 1 -delete; \
	fi

# /config is a runtime volume; drop root-owned build droppings a fresh volume inherits.
RUN find /config -mindepth 1 -maxdepth 1 ! -user abc -exec rm -rf {} +


# =============================================================================
#  k8s -- NVIDIA node-layout fixes for a Kubernetes deployment
# =============================================================================
# Omits the full image's toolchain, DinD and sshd. The Firefox VAAPI wiring is in
# `desktop`; this stage adds what a cluster needs on top -- the injected driver lands in
# the node's libdir, not Fedora's. Deployed by the chart in charts/dailytop/.
FROM desktop AS k8s

# libva-utils = vainfo; plocate is a cluster debugging convenience.
ARG K8S_PACKAGES="libva-utils plocate"

RUN if [ -n "${K8S_PACKAGES}" ]; then dnf install -y ${K8S_PACKAGES}; fi && dnf clean all

# No docker toolchain here, so the service must go or dockerd restart-loops.
RUN rm -f /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker && \
	test ! -e /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker

# Baked because this stage is NVIDIA-only. MOZ_DISABLE_RDD_SANDBOX weakens the sandbox
# around Firefox's media decoder -- required for VAAPI there, and a real trade-off.
# FIREFOX_DISABLE_AV1 forces YouTube to VP9, which pre-Ampere cards decode in hardware.
# Override it to false on Ampere+. docs/image-design.md#av1
ENV LIBVA_DRIVER_NAME=nvidia \
	NVD_BACKEND=direct \
	MOZ_DISABLE_RDD_SANDBOX=1 \
	FIREFOX_DISABLE_AV1=true


# =============================================================================
#  coder -- the desktop as a Coder (coder.com) workspace, GPU-less
# =============================================================================
# `FROM base`: CLI toolkit and VS Code, no lock screen, flatpaks or NVIDIA hooks.
# Software rendering and software H.264 encode throughout. See examples/coder-template/.
#
# The agent runs as an s6 service, NOT the entrypoint -- s6 is PID 1 and owns the whole
# session tree, so your template must set no command/args on the container.
# docs/image-design.md#the-agent-is-a-service-not-the-entrypoint
FROM base AS coder

ARG CODER_PACKAGES=""

RUN if [ -n "${CODER_PACKAGES}" ]; then dnf install -y ${CODER_PACKAGES} && dnf clean all; fi

# Matters more here than elsewhere: the agent stages its binary under /tmp, so a
# stacking /tmp makes the agent itself vanish mid-session.
RUN rm -f /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker && \
	test ! -e /etc/s6-overlay/s6-rc.d/user/contents.d/svc-docker

# dependencies.d/init-services -> start only after PUID/PGID and /config ownership.
RUN mkdir -p /etc/s6-overlay/s6-rc.d/svc-coder-agent/dependencies.d && \
	echo longrun > /etc/s6-overlay/s6-rc.d/svc-coder-agent/type && \
	touch /etc/s6-overlay/s6-rc.d/svc-coder-agent/dependencies.d/init-services

# The init script arrives BASE64-ENCODED because s6-envdir truncates every env value at
# the first newline -- a plain multi-line script arrives as just its shebang, and the
# agent silently never starts. Decoding to a FILE (not a pipe) keeps s6 supervising the
# agent directly. HOME=/config because that is this image's home, not /home/coder.
# DISPLAY=:0 tracks current bases and will move again.
# docs/image-design.md#the-init-script-must-be-base64
RUN cat > /etc/s6-overlay/s6-rc.d/svc-coder-agent/run <<'EOF'
#!/command/with-contenv bash
INIT=/run/coder-agent-init.sh

park() {
  echo "[svc-coder-agent] $1" >&2
  echo "[svc-coder-agent] parking; exiting here would s6 restart-loop this service" >&2
  exec sleep infinity
}

[ -n "${CODER_AGENT_TOKEN}" ] || park "CODER_AGENT_TOKEN unset -- not starting agent"
[ -n "${CODER_AGENT_INIT_SCRIPT_B64}" ] || park "CODER_AGENT_INIT_SCRIPT_B64 unset -- not starting agent"

printf '%s' "${CODER_AGENT_INIT_SCRIPT_B64}" | base64 -d > "$INIT" \
  || park "could not base64-decode CODER_AGENT_INIT_SCRIPT_B64"
[ -s "$INIT" ] || park "decoded init script is empty"
chmod 0755 "$INIT"

# Mirrors the s6-setuidgid shim: as root the agent becomes abc, otherwise it is already us.
if [ "$(id -u)" = "0" ]; then
  agent_user=abc
else
  agent_user="$(id -un 2>/dev/null || id -u)"
fi

echo "[svc-coder-agent] starting Coder agent as ${agent_user} (HOME=/config)"
exec s6-setuidgid abc env \
  HOME=/config \
  USER="${agent_user}" \
  SHELL=/bin/bash \
  XDG_RUNTIME_DIR=/config/.XDG \
  DISPLAY=:0 \
  WAYLAND_DISPLAY=wayland-0 \
  "$INIT"
EOF
RUN chmod +x /etc/s6-overlay/s6-rc.d/svc-coder-agent/run && \
	bash -n /etc/s6-overlay/s6-rc.d/svc-coder-agent/run && \
	touch /etc/s6-overlay/s6-rc.d/user/contents.d/svc-coder-agent

# The base offers every codec, each GPU-first; a GPU-less image wants software H.264 with
# JPEG as the fallback. An unknown name drops the stream to JPEG. SELKIES_USE_CPU must be
# "true|locked": a bare "locked" parses to the exact opposite.
# docs/troubleshooting.md#the-encoder-model-read-this-first
ENV SELKIES_ENCODER=h264enc,jpeg
ENV SELKIES_USE_CPU=true|locked

# A privileged container gets the host's GPU device nodes with no driver behind them, and
# selkies and kwin both probe them: an X11 session or a flat #181818 desktop while
# everything reports success. Only nodes on the container's own /dev tmpfs are removed,
# never a bind mount of the host's. The two env families below have OPPOSITE polarity:
# one must be deleted, the other must be present and "false".
# docs/troubleshooting.md#blank-flat-colour-desktop-the-compositors-gpu-probe
RUN mkdir -p /custom-cont-init.d
RUN cat > /custom-cont-init.d/04-no-gpu.sh <<'EOF'
#!/bin/bash
CENV=/run/s6/container_environment

if [ "$(id -u)" = "0" ] && [ "$(findmnt -no FSTYPE /dev 2>/dev/null)" = "tmpfs" ]; then
  dev=$(stat -c %d /dev)
  n=0
  for node in /dev/dri/* /dev/nvidia* /dev/nvidia-caps/*; do
    [ -c "${node}" ] || continue
    if [ "$(stat -c %d "${node}")" = "${dev}" ] && rm -f "${node}"; then
      n=$((n+1))
    else
      echo "[custom-init] WARNING: GPU-less variant: ${node} is not on this container's /dev; left in place" >&2
    fi
  done
  [ "${n}" -gt 0 ] && echo "[custom-init] GPU-less variant: removed ${n} GPU device node(s) this container inherited"
fi

# Set-ness guards downstream: these must be DELETED, not emptied.
for v in DRI_NODE DRINODE SELKIES_RENDER_DRI; do
  if [ -e "${CENV}/${v}" ]; then
    echo "[custom-init] GPU-less variant: unsetting ${v}=$(cat "${CENV}/${v}")"
    rm -f "${CENV}/${v}"
  fi
done

# Opposite polarity: read as `SELKIES_AUTO_GPU or AUTO_GPU or "true"`, so deleting these
# would re-enable the probe that blanks the stream.
for v in SELKIES_AUTO_GPU AUTO_GPU; do
  printf 'false' > "${CENV}/${v}"
done
echo "[custom-init] GPU-less variant: SELKIES_AUTO_GPU=false (compositor starts in Pixman)"
EOF
RUN chmod 0755 /custom-cont-init.d/04-no-gpu.sh && \
	bash -n /custom-cont-init.d/04-no-gpu.sh

# Baked as well as forced in the hook above, so the safe value is the default.
# LIBGL_ALWAYS_SOFTWARE keeps applications off the driverless node too -- defence in
# depth, and on its own it does NOTHING for the blank stream.
ENV SELKIES_AUTO_GPU=false
ENV AUTO_GPU=false
ENV LIBGL_ALWAYS_SOFTWARE=1

# Chromium and Electron cannot sandbox where chrome-sandbox is not setuid and the seccomp
# filter blocks the userns fallback. The base's wrapped-chromium covers the menu launcher
# by dropping the sandbox unconditionally; these two cover the CLI and VS Code, testing at
# runtime so a privileged container keeps it. docs/unprivileged.md#chromium-and-vs-code
RUN cat > /tmp/chromium-nosandbox.conf <<'EOF'

# Under a seccomp filter no sandbox is available here.
grep -q 'Seccomp:.0' /proc/1/status || CHROMIUM_FLAGS+=" --no-sandbox --test-type"
EOF
RUN grep -q 'CHROMIUM_FLAGS' /etc/chromium/chromium.conf && \
	cat /tmp/chromium-nosandbox.conf >> /etc/chromium/chromium.conf && \
	rm -f /tmp/chromium-nosandbox.conf && \
	bash -n /etc/chromium/chromium.conf && \
	grep -q 'no-sandbox --test-type' /etc/chromium/chromium.conf

# Shadows /usr/bin/code, which is earlier in PATH, and is what the desktop entries below
# are repointed at -- so the terminal and the menu take the same path.
RUN cat > /usr/local/bin/code <<'EOF'
#!/bin/bash
BIN=/usr/share/code/bin/code
if grep -q 'Seccomp:.0' /proc/1/status; then
  exec "$BIN" "$@"
fi
exec "$BIN" --no-sandbox "$@"
EOF
RUN chmod 0755 /usr/local/bin/code && \
	bash -n /usr/local/bin/code && \
	for f in /usr/share/applications/com.microsoft.VSCode.desktop /usr/share/applications/com.microsoft.VSCode.UrlHandler.desktop; do \
		grep -q '^Exec=/usr/share/code/code' "$f" && \
		sed -i 's|^Exec=/usr/share/code/code|Exec=/usr/local/bin/code|' "$f" && \
		! grep -q '^Exec=/usr/share/code/code' "$f" || exit 1; \
	done

# Coder authenticates every request at its proxy, so a PASSWORD would only add a second
# login. docs/image-design.md#no-http-basic-auth
RUN SELKIES_RUN=/etc/s6-overlay/s6-rc.d/svc-selkies/run && \
	grep -qF 'AUTH="--enable-basic-auth=true"' "$SELKIES_RUN" && \
	grep -qx '    ${AUTH} \\' "$SELKIES_RUN" && \
	sed -i \
		-e '/^AUTH=""$/d' \
		-e '/^if \[ -n "\${PASSWORD}" \]; then$/,/^fi$/d' \
		-e '/^    \${AUTH} \\$/d' \
		"$SELKIES_RUN" && \
	! grep -q 'AUTH\|PASSWORD' "$SELKIES_RUN" && \
	bash -n "$SELKIES_RUN"

# selkies self-signs into its cert path when that is empty, and the base points it at
# /config/ssl, where a volume carried over from another uid leaves the key unreadable and
# selkies exits on it. /run is per start. docs/image-design.md#tls-material-lives-in-run
RUN SELKIES_RUN=/etc/s6-overlay/s6-rc.d/svc-selkies/run && \
	grep -qx -- '    --https-cert=/config/ssl/cert.pem \\' "$SELKIES_RUN" && \
	grep -qx -- '    --https-key=/config/ssl/cert.key' "$SELKIES_RUN" && \
	[ "$(grep -c /config/ssl "$SELKIES_RUN")" = "2" ] && \
	sed -i 's|/config/ssl/|/run/ssl/|' "$SELKIES_RUN" && \
	! grep -q /config/ssl "$SELKIES_RUN" && \
	bash -n "$SELKIES_RUN"

# Runs the whole session as a non-root uid with no capabilities, for clusters enforcing a
# restricted pod security policy. Off by default: it makes PUID/PGID inert and relaxes group
# permissions on paths the init scripts write. docs/unprivileged.md
ARG UNPRIVILEGED=false

# Paths the s6 init scripts write to at runtime. Made group-writable and group-root, so
# ANY uid works provided the pod runs with gid 0, the usual convention. Extending
# this list is how you fix a new "Permission denied" from an init script.
ARG UNPRIVILEGED_PATHS="/usr/share/selkies /etc/pki/ca-trust/source/anchors \
/etc/pki/ca-trust/extracted /etc/pki/tls/certs /etc/passwd"

# s6-applyuidgid calls setgroups() unconditionally, which needs CAP_SETGID. A non-root
# container never has it EFFECTIVE -- k8s puts capabilities.add in the bounding set only
# and never sets ambient caps -- so every `s6-setuidgid abc` call site exits 111 and s6
# restart-loops that service forever. docs/unprivileged.md#no-capabilities-are-needed
RUN cat > /usr/local/bin/s6-setuidgid-unpriv <<'EOF'
#!/bin/bash
# Already the target user, so dropping privileges is a no-op: drop the username and exec.
if [ "$(id -u)" != "0" ]; then
  shift
  exec "$@"
fi
exec /package/admin/s6/command/s6-setuidgid "$@"
EOF

# An arbitrary uid has no passwd entry, and getpwuid() failures are obscure when they
# surface (plasmashell, dbus, ssh). Needs /etc/passwd group-writable, hence the path list.
# UNPRIV_USERNAME names the entry. docs/unprivileged.md#naming-the-runtime-user
RUN cat > /custom-cont-init.d/05-unpriv-passwd.sh <<'EOF'
#!/bin/bash
uid=$(id -u)
if getent passwd "${uid}" >/dev/null 2>&1; then
  exit 0
fi
name="${UNPRIV_USERNAME:-abc-unpriv}"
# The name lands in a colon-delimited field, so anything else forges a passwd line.
if ! [[ "${name}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
  echo "[custom-init] WARNING: UNPRIV_USERNAME '${name}' is not a valid user name; using abc-unpriv" >&2
  name=abc-unpriv
fi
# A duplicate name resolves to the FIRST entry, leaving getpwnam and getpwuid disagreeing.
if getent passwd "${name}" >/dev/null 2>&1; then
  echo "[custom-init] WARNING: user name '${name}' is taken; uid ${uid} left without an entry" >&2
  exit 0
fi
# x with no /etc/shadow line: resolvable by getpwuid, and no password can authenticate it.
if printf '%s:x:%s:%s:container user:/config:/bin/bash\n' "${name}" "${uid}" "$(id -g)" >> /etc/passwd 2>/dev/null; then
  echo "[custom-init] added /etc/passwd entry ${name} for uid ${uid}"
else
  echo "[custom-init] WARNING: uid ${uid} has no passwd entry and /etc/passwd is not writable" >&2
fi
exit 0
EOF

# lsiown and /docker-mods ship 0744, so a non-root container cannot execute them and
# init-adduser exits 126 -- which halts every service that depends on it.
# directory-hash ships 0555, which g=u would copy, and p11-kit can only chmod a directory
# it owns. docs/unprivileged.md#update-ca-trust-as-a-non-root-uid
RUN if [ "${UNPRIVILEGED}" = "true" ]; then \
		chmod 0755 /usr/local/bin/s6-setuidgid-unpriv && \
		bash -n /usr/local/bin/s6-setuidgid-unpriv && \
		[ "$(readlink /command/s6-setuidgid)" = "../package/admin/s6/command/s6-setuidgid" ] && \
		ln -sf /usr/local/bin/s6-setuidgid-unpriv /command/s6-setuidgid && \
		chmod 0755 /usr/sbin/lsiown /docker-mods && \
		find /etc/s6-overlay/s6-rc.d -name run -type f ! -perm -o+x -exec chmod 0755 {} + && \
		! find /etc/s6-overlay/s6-rc.d -name run -type f ! -perm -o+x | grep -q . && \
		chmod 0755 /custom-cont-init.d/05-unpriv-passwd.sh && \
		bash -n /custom-cont-init.d/05-unpriv-passwd.sh && \
		chmod u+w /etc/pki/ca-trust/extracted/pem/directory-hash && \
		chgrp -R 0 ${UNPRIVILEGED_PATHS} && \
		chmod -R g=u ${UNPRIVILEGED_PATHS} && \
		[ "$(stat -c '%A %G' /etc/pki/ca-trust/extracted/pem/directory-hash)" = "drwxrwxr-x root" ] && \
		[ "$(stat -c '%A %G' /etc/pki/tls/certs)" = "drwxrwxr-x root" ] && \
		[ "$(stat -c '%A %G' /usr/sbin/lsiown)" = "-rwxr-xr-x root" ] && \
		[ "$(stat -c '%A %G' /etc/passwd)" = "-rw-rw-r-- root" ]; \
	else \
		rm -f /usr/local/bin/s6-setuidgid-unpriv /custom-cont-init.d/05-unpriv-passwd.sh; \
	fi

# /config is a runtime volume; drop root-owned build droppings a fresh volume inherits.
RUN find /config -mindepth 1 -maxdepth 1 ! -user abc -exec rm -rf {} +

# Inert when running as root: preinit only consults it on the branch where it cannot
# chown /run itself, which is fatal otherwise. A k8s emptyDir on /run is mode 2777.
ENV S6_YES_I_WANT_A_WORLD_WRITABLE_RUN_BECAUSE_KUBERNETES=1
