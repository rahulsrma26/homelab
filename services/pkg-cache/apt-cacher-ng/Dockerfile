# apt-cacher-ng from Debian itself (the third-party images are years old)
FROM debian:trixie-slim@sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2
RUN apt-get update && apt-get install -y --no-install-recommends apt-cacher-ng wget ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY entrypoint.sh /entrypoint.sh
EXPOSE 3142
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
