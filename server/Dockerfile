# Expects a prebuilt Flutter Linux release bundle at build/linux/x64/release/bundle.
# GitHub Actions (.github/workflows/custom-server.yml) builds it before Docker.
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    TZ=Asia/Shanghai \
    LIBGL_ALWAYS_SOFTWARE=1 \
    MOODIARY_DATA_DIR=/data

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        tzdata \
        libgtk-3-0t64 \
        libglib2.0-0t64 \
        libstdc++6 \
        libblkid1 \
        liblzma5 \
        libgl1 \
        libgl1-mesa-dri \
        libegl1 \
        libgles2 \
        libsecret-1-0 \
        libjsoncpp25 \
        libnotify4 \
        libavformat60 \
        libavcodec60 \
        libavutil58 \
        libswscale7 \
        libjpeg-turbo8 \
        xvfb \
    && rm -rf /var/lib/apt/lists/*

COPY build/linux/x64/release/bundle/ /opt/moodiary/
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh \
    && chmod 0755 /opt/moodiary/moodiary_server \
    && mkdir -p /data

WORKDIR /opt/moodiary
VOLUME ["/data"]
EXPOSE 8787 8765

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD curl -fsS http://127.0.0.1:8787/health || exit 1

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
