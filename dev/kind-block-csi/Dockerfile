FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends dmsetup util-linux \
    && rm -rf /var/lib/apt/lists/*
COPY kind-block-csi /usr/local/bin/kind-block-csi
ENTRYPOINT ["/usr/local/bin/kind-block-csi"]
