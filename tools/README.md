# tools

Build and test tooling for the app catalog. Both scripts run on a dev machine,
not on a server.

| Script | What it does |
| --- | --- |
| `build-manifests.py` | Validates every `apps/*/app.yaml` and writes `dist/apps.json` |
| `smoke-test.py` | Installs an app on the throwaway VMs and checks the whole lifecycle |
| `testlab.json` | Which VMs the harness drives. No secrets. |

---

## build-manifests.py

```bash
python tools/build-manifests.py          # validate + write dist/apps.json
python tools/build-manifests.py --check   # validate only
```

The installers fetch `dist/apps.json` rather than parsing YAML, so a target
machine needs nothing but `python3` and stdlib `json`. A fresh Debian LXC has
neither PyYAML nor `yq`, and that is exactly where the Proxmox adapter runs.

**`dist/apps.json` must stay committed.** It is served from
`raw.githubusercontent.com` and every `curl | bash` install reads it. The
`.gitignore` says `website/dist`, not `dist`, for this reason.

Validation is deliberately strict — a bad manifest should fail here, on a
laptop, not halfway through an install on someone's server. It checks required
fields, unknown categories, duplicate port vars, unknown `env.from` sources,
unknown `pre_install` hooks, compose services with no image or a bad
`depends_on`, exactly one `main: true`, `health.port_var` naming a port the app
actually declares, and cross-manifest references (`alternatives`, `requires`,
`pairs_well_with`) that point at apps with no manifest yet.

It also warns when a manifest uses a native method the engine does not
implement, so we can never publish an install command for a recipe that cannot
run.

---

## smoke-test.py

```bash
python tools/smoke-test.py --app jellyfin                   # platform default mode
python tools/smoke-test.py --app jellyfin --mode native
python tools/smoke-test.py --all --platform linux
python tools/smoke-test.py --app jellyfin --published       # also curl|bash from GitHub
python tools/smoke-test.py --app jellyfin --fixture busy-host
python tools/smoke-test.py --app pihole --no-rollback --keep   # while iterating
```

### What one run does

Every app gets its VM rolled back to a known-clean snapshot **first**, so a test
can never be contaminated by the one before it. Then:

```
rollback -> fingerprint -> install -> health -> ports -> (service enabled)
         -> reinstall (must not move ports) -> uninstall keeping data
         -> data survived? -> install again -> purge
         -> app dir gone -> service stopped -> fingerprint diff
```

Ten or eleven assertions, about 100 seconds for a small app.

### The fingerprint is the point

Per-app assertions only catch what you thought to check. Before installing
anything the harness records listening ports, running services, `/opt/sudohomelab/apps`,
apt sources, apt keyrings, containers, volumes and groups — then compares after
the purge. Anything an app leaves behind shows up whether or not we predicted it.

Two lists come out of that diff:

- **expected residue** — reported, never failed on. Docker and `containerd` stay
  because purging Jellyfin must not remove the engine Immich is also using; the
  shared `media` group stays because the Media Stack relies on it.
- **unexpected residue** — fails the run. A leftover container, a stray apt
  source, a port still held.

Ambient churn (`packagekit`, `snapd`, systemd transient units, DHCP ports) is
filtered as noise.

### Recording results

A fully passing run writes into the manifest:

```yaml
tested:
  linux: { date: 2026-12-17, modes: [compose, native], result: pass }
```

Rules that matter:

- **Modes merge.** Testing `native` does not erase a `compose` pass.
- **A failure writes `null`, never `result: fail`** — so anything asking "has
  this been tested?" gets the honest answer.
- **A failure clears only its own mode.** A broken native run leaves a still-true
  compose pass alone.
- **Nothing else may write `tested`.** An app with no passing run shows as
  `planned` on the website and gets no install command, which makes shipping an
  untested app impossible by accident. The first pass also flips
  `status: planned` to `beta`.
- `--keep` and `--no-rollback` suppress recording, because the run was not clean.

### Credentials

The sudo password comes from `$SHL_TEST_PASS` or `~/.shl-testlab` (chmod 600).
It is never in the repo and never passed on a command line that shows up in
`ps`. SSH itself is keyless — the desktop key is installed on all three VMs.

### Per-platform sudo, learned the hard way

`testlab.json` records which trick each box needs, because they genuinely differ:

| Target | Method | Why |
| --- | --- | --- |
| Proxmox 104 | `root` | logs in as root |
| Ubuntu 102 | `askpass` | on 26.04 `sudo -S` fails with *"Authentication required but not attempted"* |
| TrueNAS 103 | `stdin` | `/tmp` is `noexec`, so an askpass helper cannot execute; `sudo -S -p ''` works |

TrueNAS also refuses `sudo bash -c "$(curl …)"` outright: its `log_subcmds`
setting kills a command whose text is the whole script (exit 137). Download
first, then run the file.

### Fixtures

`busy-host` is a deliberately messy snapshot of VM 102 — CasaOS holding `:80`,
Samba on `:445`, Docker already installed. It is the only way to test
port-conflict handling against a host that is genuinely busy rather than a
simulation of one.

### Adding a platform

Fill in its entry in `testlab.json` and set `enabled: true`. The harness is
data-driven; `truenas` and `proxmox` are already described and sitting disabled
until their adapters exist. No harness code changes needed.
