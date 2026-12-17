FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential tcl wget ca-certificates iproute2 logrotate pkg-config \
        procps python3 sudo systemd \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --shell /bin/bash redis-build \
    && printf '%s\n' 'redis-build ALL=(root) NOPASSWD: /bin/sh -s -- *' > /etc/sudoers.d/redis-build \
    && chmod 0440 /etc/sudoers.d/redis-build \
    && visudo -cf /etc/sudoers.d/redis-build

WORKDIR /opt/InstallScripts
COPY scripts/ scripts/
COPY templates/ templates/
COPY tests/ tests/
RUN find scripts templates tests -type d -exec chmod 0755 '{}' + \
    && find scripts templates tests -type f -exec chmod 0644 '{}' + \
    && find scripts tests -type f -name '*.sh' -exec chmod 0755 '{}' + \
    && find scripts templates tests -type f -exec sed -i 's/\r$//' '{}' +
