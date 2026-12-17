# Jellyfin

A media server you own outright. Point it at a folder of movies and shows and it gives you a
Netflix-style interface on every device in the house, with no subscription, no account and nothing
phoning home.

## Jellyfin or Plex?

Pick **Jellyfin** if you want everything free and self-contained. All features, including hardware
transcoding, are included. Nothing requires a login to our servers or anyone else's.

Pick **Plex** if polish on TV apps matters more than independence, or if family members are already
used to it. Some of Plex's better features need a Plex Pass subscription, and sign-in goes through
Plex's cloud even for a server sitting in your own house.

You can run both against the same library. The Media Stack supports exactly that.

## Hardware transcoding

Transcoding is Jellyfin converting a file on the fly because the device playing it cannot handle the
original. It is by far the heaviest thing the server does.

- **With an Intel iGPU (QuickSync)** this is nearly free - a cheap N100 mini PC handles several 4K
  streams at once. This is the single best value in home media.
- **With an NVIDIA or AMD card** it also works well, though it costs far more power than an iGPU.
- **With no GPU** the CPU does it in software. One 1080p stream is usually fine; 4K will struggle.

On Proxmox the installer passes `/dev/dri` into the LXC and adds the `jellyfin` user to `render`
and `video`. Then turn it on yourself in **Dashboard > Playback > Hardware acceleration** - the
install cannot enable it for you, because the right setting depends on your exact chip.

Most playback does not transcode at all. If the device can play the file as-is, Jellyfin just sends
it ("Direct Play") and uses almost no CPU. Good file formats beat fast hardware.

## Folder layout

Jellyfin reads the same tree the rest of the Media Stack writes to:

```
media/
  Movies/
  TV_Shows/
  Music/
```

Keep that naming and Sonarr, Radarr and Bazarr all land their files where Jellyfin expects them.
Rename the folders and you get to fix the paths in four apps instead of one.

## Gotchas

- **Libraries are not added for you.** A fresh install has no libraries at all. That is the first
  thing to do in the wizard, and the most common "it does not see my files" cause.
- **7359/udp and 1900/udp cannot be moved.** Clients and DLNA devices broadcast to those exact
  numbers. If something else on the host holds them, local discovery breaks - the server still
  works, you just have to type its address into the app instead of picking it from a list.
- **The cache folder grows.** Transcode scratch and artwork live there. It is safe to delete while
  Jellyfin is stopped, and it is excluded from backups on purpose.
- **Watch history lives in `config`.** Purging deletes it. If you only want a clean reinstall and
  not a clean slate, uninstall with *keep*.

## Backing it up

Back up `config`. That is the database, the users and the watch history - everything that would
actually hurt to lose. `cache` is disposable and your media is too large to sensibly include, so
both are left out.
