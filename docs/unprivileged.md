# Running unprivileged (restricted pod security policies)

`--target coder --build-arg UNPRIVILEGED=true` builds the desktop to run as a non-root
uid with **no capabilities**. This is what a restricted pod security policy requires,
and it is off by default because it makes `PUID`/`PGID` inert and relaxes group
permissions on paths the init scripts write.

CI publishes this as its own variant, so you do not have to build it yourself:
`dailytop:coder-unpriv` (moving) and `dailytop:coder-unpriv-ls314-<version>` (immutable —
use this one). See [releasing.md](releasing.md).

FIPS is a separate problem — see [FIPS](#fips) at the bottom.

## What the deployment must supply

Three things, and all three are load-bearing. The
[Helm chart](../charts/dailytop/README.md) sets every one of them from
`unprivileged.enabled`; this is what it writes, and what to write by hand otherwise:

```yaml
securityContext:                 # pod
  runAsNonRoot: true
  # Any uid works. Where the cluster assigns one itself, leave runAsUser unset; gid 0 is
  # the usual convention and is what makes the image's group-writable paths reachable.
  runAsGroup: 0
  fsGroup: 1000                  # or whatever the cluster allocates
  seccompProfile:
    type: RuntimeDefault
containers:
  - name: dailytop
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]            # nothing is added -- see below
    env:
      # Skips init-adduser's usermod/groupmod and init-device-perms' chmod/groupadd,
      # none of which can work unprivileged. Upstream LinuxServer variable.
      - name: LSIO_NON_ROOT_USER
        value: "true"
      # Gamepad mknod needs CAP_MKNOD; this skips the attempt.
      - name: NO_GAMEPAD
        value: "1"
    volumeMounts:
      # REQUIRED. s6-overlay's preinit refuses a root-owned /run it cannot chown, and
      # that is a fatal exit before any service starts.
      - name: run
        mountPath: /run
volumes:
  - name: run
    emptyDir: {}
```

`/run` is the one that bites first, and its failure is unambiguous:

```
preinit: fatal: /run belongs to uid 0 instead of 1000, has insecure and/or unworkable
permissions, and we're lacking the privileges to fix it.
```

An `emptyDir` on `/run` arrives mode 2777, which s6 accepts because the image bakes
`S6_YES_I_WANT_A_WORLD_WRITABLE_RUN_BECAUSE_KUBERNETES=1` — upstream's own escape hatch
for this. Chowning `/run` at build time would also work but only for one fixed
uid, so it is deliberately not done.

## No capabilities are needed

This is the opposite of the obvious guess.

`s6-applyuidgid` calls `setgroups()` unconditionally, which needs `CAP_SETGID`. Every
`svc-*` in the base drops privileges with `exec s6-setuidgid abc …`, so the natural fix
looks like granting `SETUID`/`SETGID` through a policy exception.

**That does not work.** Kubernetes and CRI-O put `capabilities.add` into the *bounding*
set only and never set *ambient* capabilities, and runc clears the permitted and
effective sets when it drops to a non-root uid. Measured in a pod with
`add: ["SETUID","SETGID"]`:

```
CapPrm: 0000000000000000
CapEff: 0000000000000000
CapBnd: 00000000000000c0     # cap_setgid,cap_setuid -- bounding set only
$ s6-setuidgid abc id
s6-applyuidgid: fatal: unable to set supplementary group list: Operation not permitted
```

So the capability grant buys nothing, and `UNPRIVILEGED=true` instead replaces
`/command/s6-setuidgid` with a shim that execs straight through when it is already
running as the target user. With the shim, **nothing needs a capability**, so the pod
satisfies the strictest stock profile with no policy exception.

Note that `PodSecurity: restricted` rejects `capabilities.add` of `SETUID`/`SETGID`
outright, so an attempt to grant them fails admission on a PSA-restricted namespace
anyway.

## What the image changes

`UNPRIVILEGED=true` changes the following, all reversible by leaving it `false`:

| Change | Why |
|---|---|
| `chmod 0755 /usr/sbin/lsiown /docker-mods` | Ship 0744, so non-root cannot execute them; `init-adduser` exits 126 and halts every dependent service |
| `chmod 0755` on any `s6-rc.d/*/run` that is not world-executable | Same failure one layer down; `init-mods-package-install` ships 0744 and halts the chain. Done with a `find` so a new offender upstream is covered; the `up` files stay 0644 because s6-rc interprets rather than execs them |
| `chgrp -R 0` + `chmod -R g=u` on `UNPRIVILEGED_PATHS` | The init scripts write into `/usr/share/selkies`, the CA trust store and `/etc/passwd` at runtime |
| `chmod u+w` on `extracted/pem/directory-hash` before the above | Lets the CA hook's `update-ca-trust extract` finish; see [update-ca-trust as a non-root uid](#update-ca-trust-as-a-non-root-uid) |
| `s6-setuidgid` shim | See above |
| `05-unpriv-passwd.sh` hook | An arbitrary uid has no `passwd` entry, and `getpwuid()` failures surface obscurely in plasmashell, dbus and ssh |

The `coder` stage also makes three changes for every build, which an unprivileged deployment depends on:

| Change | Why |
|---|---|
| Chromium conf + a `code` wrapper | Runtime-adaptive, so a privileged container keeps its sandbox; see [Chromium and VS Code](#chromium-and-vs-code) |
| selkies self-signs into `/run/ssl`, not `/config/ssl` | A key left in the workspace volume by another uid is unreadable to this one, and selkies exits rather than serve without it; see [image-design.md](image-design.md#tls-material-lives-in-run) |
| No HTTP basic auth | See [image-design.md](image-design.md#no-http-basic-auth) |

`UNPRIVILEGED_PATHS` is a build arg. **Extending it is the fix for any new "Permission
denied" from an init script** — that is the intended maintenance path, not patching the
scripts.

Note that `abc` is uid **911** in the base and `LSIO_NON_ROOT_USER` skips the `usermod`
that would move it to `PUID`. Nothing should depend on the running uid matching `abc`;
the gid-0 group permissions are what grant access.

### Naming the runtime user

`UNPRIV_USERNAME` sets the name of the entry the hook writes; it defaults to
`abc-unpriv`. The name is cosmetic — it is what `whoami`, the shell prompt and `ps` show
— but the Coder agent's `USER` follows it, so the two agree.

It applies only where the running uid has no `passwd` entry. At the baked 911 the hook
exits early and the session is plain `abc`.

Two values are rejected, both with a warning to the init log:

- Anything outside `^[a-z_][a-z0-9_-]*$`. The name lands in a colon-delimited field, so
  a value carrying a `:` writes a `passwd` line of its own choosing. The hook falls back
  to `abc-unpriv`.
- A name already present in `/etc/passwd`, `abc` among them. `getpwnam()` returns the
  first match while `getpwuid()` returns this one, so the same identity resolves to two
  different uids depending on which direction it is looked up. Here the hook adds no
  entry at all, leaving the `getpwuid()` failures it exists to prevent.

The entry carries `x` in the password field and no `/etc/shadow` line, so it resolves for
`getpwuid()` and no password authenticates it.

### The trade-off

`chmod g=u` on `/etc/passwd` makes it writable by anything running as gid 0, which is
what lets the passwd hook work for an unknown uid. This is the conventional pattern for
arbitrary-uid images and it is a real relaxation: in exchange for running with no
capabilities, the container gives up the read-only-ness of a handful of `/etc` paths.
For a single-user desktop behind authentication that is a good trade, but it is a trade.

### update-ca-trust as a non-root uid

The CA hook runs `update-ca-trust extract`, which writes three places: the bundles under `/etc/pki/ca-trust/extracted/`, the OpenSSL hash directory `extracted/pem/directory-hash/`, and hash links into it from `/etc/pki/tls/certs/`.
All three are in `UNPRIVILEGED_PATHS`, and `directory-hash` also gets `chmod u+w` first.
It ships `0555`, so `g=u` alone would leave it read-only for the group, and p11-kit's response is to `chmod` it, which only the owner can do.

Without those, the extract fails part-way and the hook logs that the CA is not trusted.
The bundles are written before the failure, so `curl`, Python and the browsers do trust it; only programs that look certificates up by hash, such as OpenSSL with `CApath`, miss it.

One line per start remains:

```
p11-kit: couldn't set directory permissions: /etc/pki/ca-trust/extracted/pem/directory-hash: Unknown error 1
```

p11-kit is restoring `0555` after writing, which again needs the owner.
The directory stays group-writable, so the next start rewrites it the same way.

## Audio

selkies runs pipewire, wireplumber and pipewire-pulse for the session under its runtime directory, `$HOME/.XDG`, and exports `PULSE_SERVER` to point at them.
Nothing is needed from the deployment.
`PULSE_RUNTIME_PATH`, required by earlier releases, is ignored: `PULSE_SERVER` takes precedence.

The session's `output` sink, which selkies records, is created when the first client connects.

## Known limitations

Three things do not work unprivileged, and all three are visible as noise in the boot log
rather than as failures:

- **`sudo` is inert.** It is setuid, and `allowPrivilegeEscalation: false` sets
  `NoNewPrivs`, so it cannot elevate. `init-selkies-config`'s `sed -i /etc/sudoers`
  also fails (`sed: couldn't open temporary file /etc/sedXXXXXX`), which leaves `NOPASSWD`
  in place — harmless because `sudo` cannot work either way.
  `/etc/sudoers` is deliberately **not** in `UNPRIVILEGED_PATHS`; a group-writable
  sudoers is a worse idea than a cosmetic error. Where an *upstream* script reaches for
  `sudo` to do something the session user could do unaided, that is a bug here and the fix
  is to drop the `sudo` — see [Firefox: cannot open display
  :0](troubleshooting.md#firefox-cannot-open-display-0) for the case that hit this.
- **Gamepad emulation is unavailable.** `init-selkies-config` does
  `mkdir -pm1777 /dev/input` and `mknod .../js0`, which need `CAP_MKNOD`. Set
  `NO_GAMEPAD=1` in the deployment to skip the attempt and quieten the log.
- **`lsiown`'s chown warnings are unavoidable and expected.** Every
  `**** Permissions could not be set … we will not provide support for it ****` line is
  upstream telling you it could not chown a path it does not need to own. The build-time
  group permissions are what make the paths usable.
  The same goes for the `chown: changing ownership of '/config/.local/...'` lines from `init-selkies-config`, which re-owns `~/.local` after installing proot-apps.

## Chromium and VS Code

Neither can sandbox here, and two separate mechanisms are closed at once:

- `chrome-sandbox` ships **not setuid** (`-rwxr-xr-x`), and `allowPrivilegeEscalation:
  false` sets `NoNewPrivs`, so the SUID sandbox could not work even if it were.
- The namespace sandbox is unavailable too: `unshare -Ur` returns `Operation not
  permitted` despite `unprivileged_userns_clone=1`, because the `RuntimeDefault` seccomp
  profile blocks `unshare`. That is seccomp, not the capability drop.

Bare Chromium therefore aborts outright:

```
FATAL: The SUID sandbox helper binary was found, but is not configured correctly.
Rather than run without sandboxing I'm aborting now.
```

The base already handles its own menu launcher — `wrapped-chromium` passes
`--no-sandbox --test-type` unconditionally. The image covers the two paths it misses,
testing `/proc/1/status` for `Seccomp: 0` at runtime instead: `/etc/chromium/chromium.conf`
(so a bare `chromium-browser` is covered) and a `/usr/local/bin/code` wrapper that the
`code` desktop entries are repointed at.

Because the test is made at runtime, **a privileged container keeps its sandbox** on those
two paths — the flag is not baked in. The menu launcher follows upstream and has no
sandbox either way. Note `Seccomp: 2` is what a stock `docker run` reports, so the
unsandboxed path is the normal one outside a `--privileged` container.

Firefox is unaffected: its sandbox uses neither setuid nor `unshare` in a way the default
profile blocks.

Dropping the sandbox is a real reduction in defence-in-depth for browser content. It buys
a desktop that runs with no capabilities, which is the trade this document describes.

## Emulating this on plain Kubernetes

Where the cluster has no policy engine of its own, Pod Security Admission reproduces the
constraints closely enough to develop against. Label the namespace:

```yaml
pod-security.kubernetes.io/enforce: restricted
pod-security.kubernetes.io/enforce-version: latest
```

`restricted` enforces `runAsNonRoot`, `allowPrivilegeEscalation: false`,
`drop: ["ALL"]` and `seccompProfile: RuntimeDefault` — the same set that matters here.

PSA also says nothing about `net.ipv4.ip_unprivileged_port_start`, which the *runtime*
sets: Docker and most containerd/kubelet setups default it to 0, so an unprivileged
process binds low ports anyway and any dependence on that goes unnoticed. CRI-O leaves it
at 1024. To catch that class locally, pass `--sysctl net.ipv4.ip_unprivileged_port_start=1024`
to `docker run`; on Kubernetes, set the same sysctl in the pod's
`securityContext.sysctls` — it is in the safe set, so no allowlisting is needed.

The one thing PSA does **not** emulate is SELinux. A cluster that assigns an MCS label
per namespace and confines the container with `container_t` will behave differently; a Debian or k3s host running
AppArmor will not reproduce any denial that comes from it. Volume relabelling and
`/dev/shm` access are the likeliest places for that to show up, so treat a clean k3s run
as necessary but not sufficient.

## FIPS

Not addressed, and not addressable on this base. The image is Fedora, whose OpenSSL
build carries no CMVP certificate, so on a FIPS-enabled node it will enter
FIPS-*restricted* mode without being FIPS-*validated* — the restrictions without the
compliance. Chromium, Electron and Firefox bundle their own crypto and sit outside system
FIPS entirely.

Real FIPS compliance means re-basing on UBI and linking the platform's validated modules,
which means leaving LinuxServer's webtop base and the whole selkies layer behind. That is
a different project, not a build arg.
