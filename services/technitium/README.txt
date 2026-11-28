Technitium DNS Server — the LAN's DNS server: local zones and records, blocking lists, encrypted
upstreams (DNS-over-HTTPS/TLS), query logs. Recursion for private networks only.

Services:
  technitium  :5380  web console (admin)
              :53    DNS (UDP and TCP)

Before deployment:
  .env — ADMIN_PASSWORD (generated; applies on the first start only), DNS_SERVER_DOMAIN.
  Port 53: nothing else on the guest may listen on it (e.g. systemd-resolved's stub: off).

First start: log in to the web console as admin; Settings → Proxy & Forwarders for the
upstreams; Zones for local records. Point clients (or the router's DHCP) at this server only
once its answers are checked (dig @<this server> <name>).

Data: ./config (settings, zones, blocking lists, logs). Copy it to move or restore the server.
Secondaries: a second Technitium as a secondary of each zone (zone transfer), set in the console.
