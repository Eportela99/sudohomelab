# Immich

The closest thing there is to Google Photos that runs in your own house. Install the app on every
phone in the family, turn on backup, and photos land on your server automatically - with search,
albums, face grouping and a map, all working offline.

If you only self-host one thing, a lot of people pick this one.

## Why this app installs differently

Immich is the catalog's clearest example of an app with **no native install**. Upstream supports
Docker only and says so plainly. It is four services that have to agree with each other, plus a
PostgreSQL build with a vector-search extension compiled in, and the project rewires them between
releases.

So on Proxmox, instead of a native LXC, the installer creates an LXC **with Docker inside it** and
runs Immich's official compose stack there. You still get one container on your host and the same
install/update/uninstall menu as everything else. It is just Docker underneath, because that is the
only thing upstream supports and pretending otherwise would get you a broken photo library.

## Read this before you trust it with your photos

**Immich is still pre-1.0 and ships breaking changes.** The project says so itself. That is why
`IMMICH_VERSION` is pinned instead of tracking `latest`, and why the Update action shows you the
release notes before moving it.

Two consequences:

1. **Do not make Immich the only copy of your photos.** Keep the originals somewhere, at least
   until you have watched a few upgrade cycles go smoothly.
2. **Read the release notes before updating.** Most releases are fine. The ones that are not will
   say so clearly, and some need manual steps.

This is not a reason to avoid it. It is a reason to keep a backup, which was true anyway.

## Its appetite

Immich is heavier than people expect, and it is the machine-learning service doing it - face
recognition and "search for a photo of a dog on a beach" need a real model in memory.

- **6 GB RAM** for all four services together is a realistic working figure
- **4 cores** keeps indexing from making the web UI sluggish
- First import of a large library will run **for hours**, pegging the CPU. That is normal and it
  only happens once.

A GPU speeds up the ML service but is genuinely optional - CPU inference works fine, just slower.

## The database image is not interchangeable

`immich-db` uses Immich's own PostgreSQL image with a vector extension built in. Swapping it for
stock `postgres` will appear to work and then break search in ways that are miserable to diagnose.
It is pinned on purpose. Leave it alone.

## Backup: both, or neither

- `library/` is your photos and videos
- `db/` is the albums, faces, search index and shared links

Backing up only the library gets your files back but loses every album and every face you ever
named. Back up both.

## Gotchas

- **The first account registered becomes admin.** Create yours immediately, then turn off public
  registration in Admin > Settings.
- **Purge really does delete your photos.** Of every app in the catalog this is the one where the
  purge warning is literal. Uninstall with *keep* unless you are certain.
- **Stop the phones before uninstalling.** Otherwise they keep trying to upload into nothing and
  you get a pile of confusing errors.
- **Postgres and Redis are not published to your LAN** - they are reachable only inside the app's
  own network. That is deliberate.
