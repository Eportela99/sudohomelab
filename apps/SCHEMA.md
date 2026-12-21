# App manifest schema

One folder per app: `apps/<id>/app.yaml` + `apps/<id>/notes.md`.

Everything else is generated from these two files — the website catalog, the category pages and
READMEs, the individual installer (`--app=<id>`), the master installer (`--apps=a,b,c`) and the
chatbot's app list. **Adding an app means adding one folder.** Nothing else gets edited.

```
apps/
  <id>/
    app.yaml      the machine-readable definition (this document)
    notes.md      the human notes: what it is for, gotchas, first steps
categories/
  <category>.yaml presentation only: name, tagline, accent, order
```

---

## Why `id` matters

`id` is the folder name, the `--app=` value, the website URL slug and the key other manifests
reference in `requires` / `alternatives` / `pairs_well_with`. **One string, everywhere.** Use the
upstream project's own name, lowercased and hyphenated: `nginx-proxy-manager`, not `npm` (collides
with Node) and not `proxy` (our old internal name). Put every other spelling in `aliases` so search
and the chatbot still find it.

---

## Top-level fields

### Identity

| Field | Req | Type | Notes |
| --- | --- | --- | --- |
| `id` | yes | string | Must equal the folder name. `^[a-z0-9][a-z0-9-]*$` |
| `name` | yes | string | Display name, upstream's own capitalisation |
| `tagline` | yes | string | One line, max ~70 chars. Shown on the card |
| `description` | yes | string | 2-4 sentences. Shown on the app page |
| `category` | yes | enum | One `categories/*.yaml` id |
| `also_in` | | [enum] | Extra categories. An app renders in all of them from this one file |
| `aliases` | | [string] | Other names people search for |
| `icon` | | string | Slug from homarr-labs/dashboard-icons. Falls back to a monogram |
| `website` / `docs` / `source` | | url | |
| `license` | | string | SPDX id, or `proprietary` |
| `tags` | | [string] | Free-form, used by search and filters |

### Discovery — feeds the chatbot (item 8)

| Field | Type | Notes |
| --- | --- | --- |
| `replaces` | string | The commercial thing it replaces: `"Google Photos, iCloud Photos"` |
| `good_for` | [string] | Plain-language jobs: `["streaming to smart TVs", "sharing with family"]` |
| `alternatives` | [id] | Other catalog apps that do the same job |
| `requires` | [id] | Hard dependency. The installer pulls these in automatically |
| `pairs_well_with` | [id] | Soft suggestion. Drives "you picked Sonarr, also want Prowlarr?" |
| `part_of_stack` | id | This app belongs to one of our pre-wired stacks |

`alternatives` and `good_for` are what make *"what is a good alternative to Plex?"* and *"I want to
scan and search my documents"* answerable. They cost a minute to write and they are the whole
difference between a catalog and a searchable catalog.

### Resources — feeds LXC sizing and `can_i_run`

```yaml
resources:
  cores: 2           # LXC vCPU, and the advisor's CPU check
  ram_mb: 2048       # working RAM, not peak
  disk_gb: 8         # what the APP needs. Not its media/library, and not
                     # the OS: the Proxmox adapter adds its own allowance
                     # for Debian and apt on top when it sizes the LXC.
needs:
  gpu: optional      # none | optional | required  (transcoding, ML)
  static_ip: false   # true = the installer insists on a fixed address (DNS, DHCP apps)
  host_network: false
  privileged: false
  devices: []        # /dev/dri, /dev/ttyUSB0, ...
```

### Ports

```yaml
ports:
  - var: JELLYFIN_PORT      # env var name the engine resolves conflicts on
    default: 8096
    label: Web UI
    protocol: tcp           # tcp | udp
    remappable: true        # false = the app genuinely cannot move (Pi-hole's 53)
    expose: true            # false = internal only, not offered to the proxy
```

On **Proxmox** each app gets its own LXC with its own IP, so collisions mostly disappear. On
**Linux** and **TrueNAS** the host is shared, so `check_ports` / `next_free_port` still run.
`remappable: false` is the signal that a conflict is fatal and must be resolved another way.

### Volumes and data

```yaml
volumes:
  - path: /config          # inside the container
    dir: config            # relative to the app's data root
    description: Database, settings and metadata
  - path: /media
    shared: true           # the common media tree, not per-app
```

A `shared: true` volume may **omit `dir`** (or set `dir: .`), which mounts the shared tree itself
rather than a subfolder of it. Jellyfin wants `/srv/media` → `/media` so it sees `Movies/` and
`TV_Shows/` directly; writing `dir: media` there produced `/srv/media/media`, which is wrong.

Whenever a manifest has any shared volume, the engine also ensures a shared group exists
(`MEDIA_GROUP`, default `media`) and group-owns the tree, so a **native** install's service user can
actually read the library. Without it, `usermod -aG media <svc>` fails on a machine where the Media
Stack was never installed.

Native installs do not use `path`; the engine maps each entry onto the app's real on-disk location
from `install.native.data_dirs`.

### Environment

```yaml
env:
  - key: TZ
    from: detect_tz        # detect_tz | host_ip | gen_secret:hex:32 | copy:OTHER_KEY
  - key: ADMIN_PASSWORD
    prompt: "Admin password"
    secret: true           # never logged, never echoed, written 0600
    required: true
  - key: PUID
    value: "1000"
```

`from:` values are the engine helpers that already exist in `media-stack.sh` (`detect_tz`,
`host_ip`, `gen_secret`). Anything `secret: true` goes through `sfile` / `ask_secret`, which already
handle 0600 files and keeping values out of the log.

`from: copy:OTHER_KEY` gives one value two names, which multi-service apps need more often than
you would think: Immich's postgres is initialised with `POSTGRES_PASSWORD` while its server
authenticates with `DB_PASSWORD`. Generating both independently produces two different secrets and a
database nobody can log into. The source must be declared earlier in the list.

An entry may add `service: <name>` to pin it to one compose service. Without it the variable goes to
every service, which keeps single-service apps simple and puts `TZ` everywhere. **Multi-service apps
usually need this.** Immich is the example: its server talks to the database through `DB_*`, while
postgres itself only understands `POSTGRES_*`. Spraying both sets at every service left postgres
uninitialised and the server with no database — it started, listened on nothing, and said nothing
useful in its logs.

---

## Install recipes

Two recipes per app. Which one runs depends on the platform:

| Platform | Recipe | Why |
| --- | --- | --- |
| **Proxmox** | `native` in a fresh LXC | Our chosen idiom. Falls back to `compose-in-lxc` when native is unsupported |
| **TrueNAS** | `compose` as a Custom App | No choice — SCALE is an appliance, you cannot install services on it |
| **Linux** | `compose` by default, `native` with `--native` | The native recipe already exists, so offering both is nearly free |

### `install.native`

`method` picks one handler. Each handler is written **once** in the engine; the manifest only
supplies its arguments.

| `method` | Arguments | Used by |
| --- | --- | --- |
| `apt-repo` | `key`, `list`, `packages`, optional `fallback_codename` | Jellyfin, Plex, Caddy, ntfy, Tailscale, Syncthing |
| `apt` | `packages` | Unbound, Mosquitto |
| `binary` | `repo`, `asset`, `bin_path`, `systemd` | Beszel, Glance, Gotify, Scrutiny |
| `script` | `url`, `args`, `pin`, **`uninstall_cmd`**, optional `pre_files` | Pi-hole, Ollama, CasaOS |
| `npm` / `pip` / `jar` / `dotnet` | `package`, `runtime`, `systemd` | Node-RED, ESPHome, Komga, the *arr apps |
| `compose-in-lxc` | — | The declared fallback when `supported: false` |

```yaml
install:
  native:
    supported: true
    method: apt-repo
    key:  https://repo.jellyfin.org/jellyfin_team.gpg.key
    list: "deb [signed-by=%KEY%] https://repo.jellyfin.org/%DISTRO% %CODENAME% main"
    fallback_codename: noble    # only used if this release has no build yet
    packages: [jellyfin]
    service: jellyfin         # systemd unit to enable + start
    user: jellyfin            # created by the package here; the engine creates it otherwise
    data_dirs:
      config: /etc/jellyfin
      data:   /var/lib/jellyfin
      cache:  /var/cache/jellyfin
```

**Placeholders** the engine expands in `list`:

| Placeholder | Becomes |
| --- | --- |
| `%KEY%` | the keyring path it just wrote (`/etc/apt/keyrings/<id>.gpg`) |
| `%DISTRO%` | `debian` or `ubuntu`, from `/etc/os-release` |
| `%CODENAME%` | this machine's actual release codename |

**Do not hardcode a distro or a codename.** The Jellyfin pilot proved why: pointing Ubuntu at
Jellyfin's Debian suite installs a `jellyfin-ffmpeg` that depends on `libbluray2`, which Ubuntu does
not ship, and apt gives up with an unsolvable dependency graph three minutes in. Vendors publish
per-distro suites (`ubuntu/resolute`, `debian/trixie`) and they are not interchangeable.

Before writing the sources file the engine **probes** `<url>/dists/<suite>/Release`. If this release
has no build, it tries `fallback_codename` and says so; if that is missing too it stops with
*"publishes no packages for ubuntu 'resolute' — install it with Docker instead"*. That turns a
confusing apt failure into one clear sentence.

`post_install_cmd` and `pre_files` both expand `%KEY%` for every env key **and every port var**,
plus `%MEDIA_GROUP%`, and `pre_files` additionally gets `%HOST_IP%`, `%CIDR%` and `%INTERFACE%`.
Ports matter here: Pi-hole has to be told its own admin port after its installer has run, and with
ports left unsubstituted the literal string went to `pihole-FTL`, which quietly kept the default.

`pre_files` writes config an upstream installer reads *before* it runs, because several projects
only have a real unattended mode once their seed file exists. Pi-hole is the case in point: with no
`/etc/pihole/setupVars.conf`, `--unattended` still opens an ncurses dialog about the static IP, finds
no terminal, and exits. Placeholders: `%HOST_IP%`, `%CIDR%`, `%INTERFACE%`, and any env key as
`%KEY%`. The engine also runs upstream installers with `TERM` set, since an ncurses installer aborts
over a non-tty ssh otherwise.

`pre_install` hooks run **before the port check**, because freeing a port is often exactly what
they are for. Pi-hole cannot start until `systemd-resolved` lets go of `:53`, and with the check
first the install refused before the hook ever ran.

**Any hook that changes the host must have an undo**, run on uninstall. `free_port_53` disables
systemd-resolved's stub listener, so `unhook_free_port_53` puts it back - otherwise removing Pi-hole
leaves the machine with no DNS of its own. The smoke test's fingerprint is what caught this: the
diff showed `- ports: 53` after a purge.

### The three shapes of an apt repository

`list:` is a one-line deb entry and the **suite** (the field after the URL) comes in three shapes.
Getting this wrong does not produce a packaging error - it produces a confident, wrong message that
the app has no packages for your release.

| Shape | Example | What the manifest writes |
| --- | --- | --- |
| **Per-release** | Jellyfin: `ubuntu/noble`, `debian/trixie` | `%DISTRO% %CODENAME%` + a `fallback_codename` |
| **Fixed suite** | Plex: one suite called `public` for everyone | the literal suite, no `%CODENAME%` |
| **Flat repo** | Audiobookshelf: no `dists/` tree at all | `./` as the suite, no component |

The engine probes the repository before writing the sources file, and it reads the suite out of the
`list:` line to do it. Only a `%CODENAME%` suite is substituted and only that case uses
`fallback_codename` - probing a fixed or flat repo for this machine's codename asks for a URL that
was never going to exist.

A flat repository keeps `Release` at the root rather than under `dists/<suite>/`, and some repos
sign in place and publish only `InRelease`; the probe accepts either.

### `purge_cmd` - for what a package's postrm forgets

```yaml
install:
  native:
    purge_cmd:
      - "getent group audiobookshelf >/dev/null && groupdel audiobookshelf || true"
```

The mirror image of `uninstall_cmd`: it runs **last** (after the packages are purged and the repo
removed) and **only on a purge**. A Debian package may create a system user and group in its
postinst and remove neither in its postrm, so `apt-get purge` takes the files and leaves the
account - which the fingerprint reports as unexpected residue, correctly.

It cannot live in `uninstall_cmd`, which runs while the app is still installed: deleting a service
account out from under a running unit, before apt has purged anything, is how a package ends up
half-removed. And it must not run on a plain uninstall, which keeps the data - an account that owns
that data has to stay with it.

### `uninstall_cmd` - required for the `script` method

```yaml
    uninstall_cmd:
      - "yes | pihole uninstall"
```

The generic native uninstall disables `service` and apt-purges `packages`. That is a complete
removal for `apt` and `apt-repo`, and **nothing at all** for `script`: a script install declares no
packages, so the engine has no list to purge and the upstream installer's files, users, groups and
units all survive a purge. Pi-hole's smoke test showed the visible edge of it - `+ groups: pihole`
left behind - but `/etc/pihole`, `/etc/.pihole`, `/opt/pihole`, `/usr/local/bin/pihole`, the FTL
unit and the sudoers drop-in were all still there too.

So for `method: script` the validator **errors** without it. Write the project's own uninstaller:
it is the only thing that knows what its installer did.

- Runs **first**, before the service is disabled or any package is purged. An uninstaller that
  finds its own service already gone tends to stop half way.
- Same expansion as `post_install_cmd` (env keys, port vars, `%MEDIA_GROUP%`) and the same
  `{cmd, when}` form. `load_env` does **not** run on the uninstall path, so an env placeholder has
  no value there and the engine warns rather than passing a literal `%KEY%` to the shell.
- Runs with `TERM` and `DEBIAN_FRONTEND=noninteractive`, like `native_script`.
- **Expect to pipe `yes` into it.** Upstream uninstallers routinely ask y/N with no unattended
  flag - Pi-hole's asks twice.
- A failure warns and carries on. The rest of the uninstall still has to happen.

Our own hooks are still ours to undo: `uninstall_cmd` handles what *upstream* installed,
`run_undo_hooks` handles what *we* changed (see `free_port_53` above). Pi-hole needs both.

**When native genuinely is not possible, say so and say why:**

```yaml
install:
  native:
    supported: false
    reason: >-
      Upstream supports Docker only and documents no native install path.
    fallback: compose-in-lxc
```

The installer prints that `reason` to the user before creating a Docker-in-LXC container. Being
honest here is the feature — it is the difference between "this app is missing" and "here is why
this one works differently."

### `install.compose`

Single-service shorthand:

```yaml
install:
  compose:
    image: jellyfin/jellyfin:latest
```

Multi-service long form, for apps that are really a small stack:

```yaml
install:
  compose:
    services:
      immich-server: { image: "...", main: true }
      immich-redis:  { image: "..." }
```

`main: true` marks the service the health check and the published port belong to.

`container_name` is generated as `sudohomelab-<app>-<service>` (or just `sudohomelab-<app>` when the
service is the app). It has to carry the app id because container names are **global** in Docker: two
apps that both have a service called `redis` would otherwise fight over one name.

`health.needs` lists packages the check itself requires. Pi-hole verifies itself with `dig`, which
Ubuntu ships but a bare Debian LXC does not - and without this the failure reads as "the app did not
come up" rather than "dig is missing".

---

## Lifecycle

```yaml
health:
  type: http               # http | tcp | cmd
  path: /health
  port_var: JELLYFIN_PORT
  expect: 200              # or expect_body: "pong"
  timeout: 90
  needs: []                # packages the check itself needs, for type: cmd

first_login: >-
  Open the web UI and run the setup wizard. There is no default password.

post_install:
  - "Point your libraries at /media - the Media Stack uses the same tree."

uninstall:
  keep:  "Removes the app and leaves your settings and library in place."
  purge: "Removes the app and deletes its settings and database. Your media is never touched."
  safe:  "Nothing else depends on this."       # shown as a warning when it is not true

backup:
  paths: [config]          # what a backup must capture; media/ is excluded by default
```

## Platform overrides

Anything above can be overridden per platform. Keep these small — a manifest that needs big
overrides is usually two apps wearing a trenchcoat.

```yaml
platforms:
  truenas:
    volumes:
      - { path: /config, dir: config, dataset: true }
  proxmox:
    resources: { cores: 4 }     # transcoding wants more in an LXC
```

## Status and test record

Written by the smoke-test harness, not by hand:

```yaml
status: beta                 # planned | beta | ready
tested:
  linux:   { date: 2026-12-20, version: "10.10.3", result: pass }
  proxmox: { date: 2026-12-20, version: "10.10.3", result: pass }
  truenas: null
```

The website badge reads this. An app with `tested: null` everywhere shows as **planned** and gets no
install command, which makes it impossible to ship an untested app by accident.

---

## Rules

1. **No app-specific code in the engine.** If a manifest cannot express it, the schema is missing a
   field — add the field, do not special-case the app.
2. **`notes.md` is the single home for prose.** It renders on the site and prints after install.
   Never duplicate it into `description`.
3. **Secrets are generated, never defaulted.** `gen_secret`, never `changeme`.
4. **An untested app has no install command.** The harness writes `tested`, nothing else does.
5. **Wiring belongs in the stack bundle, not the app.** `pairs_well_with` is a suggestion; the
   actual API-key exchange lives in the stack definition, so a solo install stays simple.

---

## What the pilots settled

- **`depends_on` is enough.** Compose orders the services itself; the schema does not need its own
  dependency graph. Validated against Immich's four services.
- **Yes, native installs need `pre_install` hooks.** Pi-hole cannot run until port 53 is free.
  Implemented: `free_port_53`, `require_static_ip`.
- **`remappable: false` stops the install** with the name of the process holding the port. Moving
  someone else's service out of the way is not ours to do.
- **One `data_dirs` map is enough** so far (Jellyfin scatters state across four paths and fits).
- **Repos must be distro-aware** — see the placeholder table above. This was the one real design
  hole the pilots found.
- **A `script` install needs the project's own uninstaller.** `uninstall_cmd`, run before
  anything else and required by the validator. See the section above.
- **Installs must be idempotent on ports.** A reinstall saw its own running container on 8096 and
  politely moved to 8097. The engine now re-adopts the ports in `state.json`.

## Still open

- **`install.native.user` is never read by the engine.** Jellyfin and Plex both declare it and it
  documents which user the package creates, but nothing acts on it - the service runs as whatever
  the package's unit says, and group membership is handled by an explicit `post_install_cmd`. Either
  wire it up or mark it informational; right now it reads like a setting.
- **Template units are untested.** Syncthing's package ships `syncthing@.service` and has to be
  enabled as `syncthing@<user>`, which `native_enable_service` would pass through verbatim - but
  nothing has exercised that, and the instance user has to exist first.


- `binary`, `npm`, `pip`, `jar` and `dotnet` handlers are **not implemented yet** — manifests using
  them validate with a warning and the installer refuses with a clear message. Build them when the
  first app needs one.
- `tested:` is written by `tools/smoke-test.py` and by nothing else. Nothing may claim a platform
  until the harness fills it in.
