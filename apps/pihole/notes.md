# Pi-hole

Pi-hole blocks ads for **every device on your network at once**, including the ones you cannot
install an ad blocker on: smart TVs, phone apps, consoles, that cheap streaming stick. It works by
being your DNS server and refusing to look up domains that only exist to serve ads and trackers.

Point your router's DNS at it and the whole house is covered. Nothing to install on the devices.

## The one thing to understand first

**Pi-hole becomes critical infrastructure the moment you point your router at it.** If it goes
down, every device on the network loses the ability to resolve names - which looks exactly like
"the internet is broken" to everyone else in the house.

Three consequences, and they shape how the installer behaves:

1. **It demands a static IP.** If DHCP ever hands it a different address, your router is pointing
   at nothing and DNS stops network-wide. The installer will not continue without a fixed address.
2. **Do not set a second DNS server on your router.** It feels like sensible redundancy. What
   actually happens is devices use whichever answers first, so ads come back at random and you
   cannot tell why. One DNS server, and make it this one.
3. **Point the router somewhere else before you uninstall it.** Otherwise the network loses DNS the
   second the service stops.

## Why native, not Docker

Most apps in the catalog are Docker-first with native as our addition. Pi-hole is the reverse: the
`curl | bash` installer is the project's **own primary, supported method**, and it integrates
properly with systemd and the host's networking.

The one genuine fight is **port 53**. On a stock Debian or Ubuntu, `systemd-resolved` already holds
it. The installer disables only resolved's DNS stub listener and leaves the host itself able to
resolve names - the same approach the Private DNS Stack script already uses and has been tested
with. If something else holds 53, you get told what it is before anything is changed.

Port 53 cannot be moved to another number. A DNS server on port 5353 is not a DNS server as far as
your devices are concerned.

## The admin UI is on 8080, not 80

Pi-hole v6 serves its admin page on port 80 by default. We move it to **8080** because port 80 is
the single most contested port on a home server - a reverse proxy, CasaOS, or any web app will want
it. If you are running Pi-hole in its own LXC with its own IP, nothing else is competing and you can
move it back to 80 if you prefer.

## Pi-hole or AdGuard Home?

Close call, and both are good.

- **Pi-hole** has been around longer, has a bigger community and more documentation for odd
  problems, and pairs naturally with Unbound for private lookups.
- **AdGuard Home** is a single binary with DNS-over-HTTPS and DNS-over-TLS built in, and a more
  modern interface out of the box.

If you have no strong feeling, take Pi-hole for the community. If you specifically want encrypted
upstream DNS without adding a second app, take AdGuard Home.

## What to add next

- **Unbound** makes the lookups themselves private. Pi-hole decides *what* to block; without
  Unbound it still asks Google or Cloudflare for everything it does allow.
- **Nginx Proxy Manager** turns `192.168.1.50:8096` into `jellyfin.home`, using Pi-hole's local DNS
  records. This is the quality-of-life upgrade people end up liking most.

Both together are the Private DNS Stack, which installs and wires all three in one go.

## Gotchas

- **Nothing is blocked until you change your router.** Installing Pi-hole alone does nothing - it
  has to actually be your DNS server. This is the single most common "it is not working".
- **Some things break when blocked.** Occasionally an app needs a domain on a blocklist. The
  Query Log shows you exactly what was refused, and whitelisting takes one click.
- **It does not block YouTube ads.** Those come from the same domain as the video, so DNS cannot
  separate them. Nothing DNS-based can do this - be suspicious of anything claiming otherwise.
- **Query history is in `config`.** Purge deletes it along with your whitelists and local DNS
  records. Uninstall with *keep* if you intend to come back.
