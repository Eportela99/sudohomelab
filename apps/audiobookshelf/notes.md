# Audiobookshelf — build notes

## A flat apt repository

`https://advplyr.github.io/audiobookshelf-ppa` is a **flat repository**: the suite is `./`, there is
no `dists/` tree, and `Release` sits at the root. The engine's probe only knew how to build
`<url>/dists/<suite>/Release`, so it declared the repo broken. Fixed alongside Plex's fixed-suite
case — the probe now special-cases `./` and also accepts an `InRelease`-only repository.

## ffmpeg is a real dependency, and the package does not declare it

Without `ffmpeg` and `ffprobe`, Audiobookshelf imports books and reports every one of them as 0:00
with no error anywhere in the UI. The package does not depend on them, so the manifest installs
ffmpeg and writes `FFMPEG_PATH` / `FFPROBE_PATH` into `/etc/default/audiobookshelf` — the same two
lines the community-scripts installer adds, for the same reason.

The write is `grep -q … ||` guarded so a reinstall does not append the block twice.

## Data lives under /usr/share

`data_dirs.config` is `/usr/share/audiobookshelf` — unusual, but that is where the Debian package
puts the database and metadata. Both are in `backup.paths`: the app's own scheduled backups land in
`metadata/`, so backing up only `config` would miss them.

## Health check

`/healthcheck` returns 200 before the root account exists, which is what a fresh install needs. `/`
serves the SPA and answers 200 even when the server is still starting, so it would pass too early.
