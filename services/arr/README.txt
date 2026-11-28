arr stack — Seerr (requests) → Sonarr / Radarr → Prowlarr (indexers) → qBittorrent (through a VPN)
and/or rdtclient (Real-Debrid); Bazarr (subtitles), Profilarr v2 (profiles), FlareSolverr.

Services:
  seerr        :5055  requests; sends them to Sonarr / Radarr
  sonarr       :8989  TV
  radarr       :7878  films
  prowlarr     :9696  indexers, synced into Sonarr and Radarr
  flaresolverr        Prowlarr's proxy for Cloudflare-protected indexers (not published)
  bazarr       :6767  subtitles for Sonarr's and Radarr's library
  profilarr    :6868  quality profiles and custom formats, synced into Sonarr / Radarr (v2)
  rdtclient    :6500  Real-Debrid download client (Sonarr / Radarr add it as qBittorrent)
  qbittorrent  :8080  torrent client (COMPOSE_PROFILES in .env: torrent-vpn, torrent-no)
  gluetun             torrent-vpn only: qBittorrent's traffic goes through the VPN, or nowhere

torrent-vpn: the guest needs /dev/net/tun. Without a forwarded port from the VPN provider,
peers can't connect in (downloads still work, slower).

Folders in DATA_DIR (/data inside the containers; create them owned by PUID):
  torrents/tv, torrents/movies   qBittorrent's categories (save paths)
  torrents/rdt                   rdtclient's downloads (it sees only torrents/, as /data/torrents)
  media/tv, media/movies         Sonarr's and Radarr's root folders (imports are hardlinks)

First start:
  1. qBittorrent: the first password is in `docker logs qbittorrent`; change it in its web UI.
     Default save path /data/torrents; categories tv → /data/torrents/tv, movies → /data/torrents/movies.
  2. Prowlarr: add indexers; Settings → Apps: Sonarr http://sonarr:8989, Radarr http://radarr:7878
     (their API keys: Settings → General in each), Prowlarr server http://prowlarr:9696.
  3. Sonarr / Radarr: root folder /data/media/tv or /data/media/movies; download client
     qBittorrent, host qbittorrent, port 8080, category tv or movies.
  4. Seerr: sign in with Jellyfin (or Plex/Emby), then add Sonarr and Radarr (host sonarr / radarr).
  5. Prowlarr: Settings → Indexers → add a FlareSolverr proxy, http://flaresolverr:8191, with a tag;
     give that tag to the indexers behind Cloudflare.
  6. rdtclient: create its login on first visit; Settings → Provider: Real-Debrid and its API token;
     download path /data/torrents/rdt. In Sonarr / Radarr add a qBittorrent client: host rdtclient,
     port 6500, that login, category tv / movies.
  7. Bazarr: Settings → Sonarr / Radarr: host sonarr / radarr, their API keys; add subtitle providers.
  8. Profilarr (behind a proxy: PROFILARR_URL set, else "Cross-site POST form submissions are
     forbidden"; then only that address works): create its login; add Sonarr and Radarr (http://sonarr:8989, http://radarr:7878, API
     keys), link a profile database, sync.

Data: sonarr/, radarr/, prowlarr/, seerr/, qbittorrent/, bazarr/, profilarr/, rdtclient/ in this folder;
downloads and the library in DATA_DIR.
