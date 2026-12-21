# Plex — build notes

## Why the repo URL here is not the one everybody writes down

`https://downloads.plex.tv/repo/deb` 404s on its `dists/` tree. The repository that actually serves
packages is **`https://repo.plex.tv/deb`**, with the signing key still on `downloads.plex.tv`
(`/plex-keys/PlexSign.v2.key`). Both were probed live before this manifest was written; the
community-scripts installer uses the same pair.

## Fixed suite, not a codename

Plex publishes **one suite, `public`**, for every distro and release. That broke the engine's
pre-flight probe, which assumed the manifest's suite was always this machine's codename and so asked
for `dists/resolute/Release` — a 404, reported to the user as "Plex publishes no packages for ubuntu
'resolute'", which is simply untrue. Fixed in `core/engine.sh`: the probe now reads the suite out of
the `list:` line and only substitutes `%CODENAME%` when the manifest actually asks for it.

## Host networking is not optional

Plex advertises the address it thinks it has. On a bridged Docker network it advertises the bridge
address, so LAN clients handed a `172.16.x.x` URL cannot connect — the TVs show the server as
unavailable while the web UI works perfectly, which sends you looking at the wrong layer for hours.
This is the same failure that took an evening to diagnose on the NAS (gateway/Plex notes in the
server change log). `needs.host_network: true`.

## Port 32400 cannot move

`remappable: false`. Plex clients and plex.tv both expect it; moving it breaks remote access and
every app's auto-discovery. If something else holds 32400 the engine reports the conflict instead of
quietly shifting the port, which is the right answer for this app.

## Claim token

`PLEX_CLAIM` from plex.tv/claim links the server to an account on first boot, but **expires after
four minutes**, so it is prompted for at install time and never written to state. Skipping it is
fine — you can sign in from the web UI instead.

## Health check

`/identity` answers 200 before any account is linked. `/web` redirects and needs a session, so it is
useless as a probe on a fresh install.
