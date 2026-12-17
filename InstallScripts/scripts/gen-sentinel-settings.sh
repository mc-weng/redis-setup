#!/bin/bash -p
case "${BASH_VERSION:+bash}:$-" in
    bash:*p*) ;;
    *) exec /bin/bash -p "$0" "$@" ;;
esac
PATH=/usr/sbin:/usr/bin:/sbin:/bin

# Validate the checkout before sourcing any project code as root.
trusted_setup_source() {
    local entry file owner mode
    [[ $EUID == 0 ]] || return 1
    entry=$(realpath -e -- "${BASH_SOURCE[0]}") || return 1
    TRUSTED_SOURCE=${entry%/*}/$1
    for file in "$entry" "$TRUSTED_SOURCE"; do
        [[ -f $file && ! -L $file ]] || return 1
        read -r owner mode < <(stat -c '%u %a' -- "$file") || return 1
        [[ $owner == 0 && $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 )) || return 1
    done
    file=${entry%/*}
    while :; do
        [[ -d $file && ! -L $file ]] || return 1
        read -r owner mode < <(stat -c '%u %a' -- "$file") || return 1
        [[ $owner == 0 && $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 )) || return 1
        [[ $file != / ]] || break
        file=${file%/*}
        file=${file:-/}
    done
}
trusted_setup_source gen-redis-settings.sh || {
    printf '%s\n' 'redis-setup: Use sudo with a trusted root-owned script tree. Every parent directory and sourced script must block group and other writes.' >&2
    exit 1
}
source "$TRUSTED_SOURCE"
unset TRUSTED_SOURCE
setup_generate sentinel "$@"
