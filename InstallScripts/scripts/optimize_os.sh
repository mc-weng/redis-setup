#!/bin/bash -p
case "${BASH_VERSION:+bash}:$-" in
    bash:*p*) ;;
    *) exec /bin/bash -p "$0" "$@" ;;
esac
set -eu
umask 022
PATH=/usr/sbin:/usr/bin:/sbin:/bin

if [ "$(id -u)" -ne 0 ]; then
    printf '%s\n' 'Run optimize_os.sh as root on the Redis VM.' >&2
    exit 1
fi

# Host tuning also runs from the trusted checkout used for instance setup.
path=$(realpath -e -- "$0")
while :; do
    [ ! -L "$path" ] && [ "$(stat -c %u -- "$path")" = 0 ] || {
        printf 'Unsafe Redis Setup path: %s\n' "$path" >&2
        exit 1
    }
    mode=$(stat -c %a -- "$path")
    case "$mode" in
        *[2367]?|*[2367]) printf 'Writable Redis Setup path: %s\n' "$path" >&2; exit 1 ;;
        [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
        *) printf 'Cannot verify Redis Setup path: %s\n' "$path" >&2; exit 1 ;;
    esac
    [ "$path" != / ] || break
    path=${path%/*}
    path=${path:-/}
done

exec 9>/run/redis-setup.lock
flock -x 9
sysctl_file=/etc/sysctl.d/99-zz-redis-setup.conf
thp_unit=/etc/systemd/system/redis-setup-thp.service
sysctl_stage=$(mktemp /etc/sysctl.d/.redis-setup.XXXXXXXX)
thp_stage=
trap 'rm -f -- "$sysctl_stage"; if [ -n "$thp_stage" ]; then rm -f -- "$thp_stage"; fi' EXIT
trap 'exit 1' HUP INT TERM
thp_stage=$(mktemp /etc/systemd/system/.redis-thp.XXXXXXXX)

cat >"$sysctl_stage" <<'SETTINGS'
# Managed by Redis Setup.
vm.overcommit_memory=1
vm.swappiness=30
net.core.somaxconn=65535
net.ipv4.tcp_max_syn_backlog=65535
SETTINGS

cat >"$thp_stage" <<'UNIT'
# Managed by Redis Setup.
[Unit]
Description=Set Transparent Huge Pages to never for Redis

[Service]
Type=oneshot
ExecStart=/bin/sh -ec 'for setting in enabled defrag; do path=/sys/kernel/mm/transparent_hugepage/$$setting; if [ -e "$$path" ]; then echo never >"$$path"; fi; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

publish() {
    if [ -e "$2" ] || [ -L "$2" ]; then
        if [ -L "$2" ] || [ ! -f "$2" ] ||
            [ "$(head -n 1 -- "$2")" != '# Managed by Redis Setup.' ]; then
            printf 'Refusing to overwrite unmanaged settings: %s\n' "$2" >&2
            exit 1
        fi
        if cmp -s -- "$1" "$2"; then
            rm -f -- "$1"
            return
        fi
    fi
    chmod 0644 "$1"
    mv -fT -- "$1" "$2"
}

publish "$sysctl_stage" "$sysctl_file"
publish "$thp_stage" "$thp_unit"
sysctl -p "$sysctl_file"
systemctl daemon-reload
systemctl enable redis-setup-thp.service
systemctl restart redis-setup-thp.service

for setting in enabled defrag; do
    path="/sys/kernel/mm/transparent_hugepage/$setting"
    if [ -e "$path" ] && ! grep -Fq '[never]' "$path"; then
        printf 'THP did not apply to %s\n' "$path" >&2
        exit 1
    fi
done
