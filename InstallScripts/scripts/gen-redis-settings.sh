#!/bin/bash -p
case "${BASH_VERSION:+bash}:$-" in
    bash:*p*) ;;
    *) exec /bin/bash -p "$0" "$@" ;;
esac

# Shared rendering and input checks for both instance types.
setup_die() { printf 'redis-setup: %s\n' "$*" >&2; exit 1; }

setup_init() {
    set +x
    set +x
    set -euo pipefail
    export LC_ALL=C
    PATH=/usr/sbin:/usr/bin:/sbin:/bin
    umask 077
    [[ $EUID == 0 ]] || setup_die 'Run as root.'
    ROLE=$1
    local script directory
    script=$(realpath -e -- "${BASH_SOURCE[0]}") || setup_die 'Cannot resolve the setup script path.'
    SCRIPT_DIR=${script%/*}
    setup_root_path "$script" file || setup_die 'The setup script must be root-owned and protected from writes.'
    directory=${SCRIPT_DIR:-/}
    while :; do
        setup_root_path "$directory" directory || setup_die "Unsafe setup parent directory: $directory"
        [[ $directory != / ]] || break
        directory=${directory%/*}
        directory=${directory:-/}
    done
    TEMPLATE_ROOT=$SCRIPT_DIR/../templates
    SERVER=/usr/local/bin/redis-server
    SENTINEL=/usr/local/bin/redis-sentinel
    RECEIPT=/usr/local/bin/.redis-setup-version
    LOCK=/run/redis-setup.lock
    STATE_ROOT=/opt/redis
    LOG_ROOT=/var/log/redis
    UNIT_ROOT=/etc/systemd/system
    META_ROOT=$STATE_ROOT/.redis-setup
}

setup_usage() {
    if [[ $ROLE == redis ]]; then
        setup_die 'Expected PORT ["slaveof HOST PORT" or "replicaof HOST PORT"] [--bind IP] [--protected-mode=yes|no] [--maxmemory SIZE] [--persistence=cache|rdb] [--auth=none|password|acl] [--acl-prefix PREFIX] [--password-file FILE] [--app-password-file FILE --replication-password-file FILE --monitoring-password-file FILE --ops-password-file FILE].
Redis v7/v8 only: --maxmemory takes positive bytes or b, k, kb, m, mb, g, gb. Fresh default is 70% of MemTotal. Retained limits must match.'
    fi
    setup_die 'Expected PORT MASTER_GROUP MASTER_HOST MASTER_PORT [--bind IP] [--protected-mode=yes|no] [--auth=none|password|acl] [--acl-prefix PREFIX] [--redis-auth=none|password|acl] [--redis-password-file FILE] [--sentinel-password-file FILE] [--sentinel-peer-password-file FILE] [--ops-password-file FILE].'
}

setup_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )) ||
        setup_die 'Ports must be decimal numbers from 1 to 65535 without leading zeros.'
}

setup_listener_port() {
    local threshold_file=/proc/sys/net/ipv4/ip_unprivileged_port_start threshold=1024
    if [[ -e $threshold_file ]]; then
        read -r threshold < "$threshold_file" || setup_die "Cannot read $threshold_file."
    fi
    [[ $threshold =~ ^(0|[1-9][0-9]{0,4})$ ]] && (( 10#$threshold <= 65535 )) ||
        setup_die "Invalid unprivileged port threshold in $threshold_file."
    (( 10#$PORT >= 10#$threshold )) ||
        setup_die "Port $PORT is below the host's unprivileged port threshold ($threshold)."
}

setup_paths() {
    setup_port "$1"
    PORT=$1
    NAME=${ROLE}_$PORT
    INSTANCE=$STATE_ROOT/$NAME
    CONFIG=$INSTANCE/$NAME.conf
    LOG=$LOG_ROOT/$NAME.log
    UNIT=$UNIT_ROOT/$NAME.service
    META=$META_ROOT/$NAME
}

setup_exists() { [[ -e $1 || -L $1 ]]; }

# Require a real root-owned file/directory that unprivileged users cannot modify.
setup_root_path() {
    [[ ! -L $1 ]] || return 1
    if [[ $2 == directory ]]; then [[ -d $1 ]] || return 1
    else [[ -f $1 ]] || return 1
    fi
    local owner mode
    read -r owner mode < <(stat -c '%u %a' -- "$1") || return 1
    [[ $owner == 0 && $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 ))
}

setup_lock() {
    setup_root_path "${LOCK%/*}" directory || setup_die 'Unsafe host lock directory.'
    if ! setup_exists "$LOCK"; then
        (set -o noclobber; : > "$LOCK") 2>/dev/null || :
    fi
    setup_root_path "$LOCK" file || setup_die 'Unsafe host lock file.'
    exec 9< "$LOCK"
    flock -x 9 || setup_die 'Cannot acquire host lifecycle lock.'
}

setup_version() {
    local output reported installed_version='' number='(0|[1-9][0-9]*)' version_pattern
    version_pattern="(^|[[:space:]])v=($number\.$number\.$number)(\$|[[:space:]])"
    local directory
    for directory in / /usr /usr/local "${SERVER%/*}"; do
        setup_root_path "$directory" directory || setup_die "Unsafe Redis binary directory: $directory"
    done
    setup_root_path "$SERVER" file && [[ -x $SERVER ]] ||
        setup_die 'redis-server must be a trusted root-owned executable in /usr/local/bin.'
    if setup_exists "$RECEIPT"; then
        setup_root_path "$RECEIPT" file || setup_die 'Unsafe Redis build receipt.'
        local header hashes program
        header=$(head -n 1 -- "$RECEIPT")
        installed_version=${header%% *}
        [[ $installed_version =~ ^$number\.$number\.$number$ ]] ||
            setup_die 'Redis publication record is invalid or installation was interrupted.'
        case $header in
            "$installed_version")
                printf '%s\n' "$installed_version" | cmp -s - "$RECEIPT" ||
                    printf '%s' "$installed_version" | cmp -s - "$RECEIPT" ||
                    setup_die 'Invalid legacy Redis receipt.' ;;
            "$installed_version passed"|"$installed_version skipped")
                for program in redis-cli redis-benchmark; do
                    setup_root_path "${SERVER%/*}/$program" file && [[ -x ${SERVER%/*}/$program ]] ||
                        setup_die "Unsafe or missing published $program."
                done
                hashes=$(cd "${SERVER%/*}" && sha256sum redis-server redis-cli redis-benchmark)
                printf '%s\n%s\n' "$header" "$hashes" | cmp -s - "$RECEIPT" ||
                    setup_die 'Redis binaries differ from the publication record.' ;;
            *) setup_die 'Invalid Redis publication record.' ;;
        esac
    fi
    output=$("$SERVER" --version 2>/dev/null) || setup_die 'Cannot read Redis server version.'
    [[ $output =~ $version_pattern ]] ||
        setup_die 'Redis server did not report a canonical version.'
    VERSION=${BASH_REMATCH[2]}
    MAJOR=${VERSION%%.*}
    [[ -z $installed_version || $installed_version == "$VERSION" ]] ||
        setup_die 'Redis build receipt differs from the detected version.'
    if [[ $ROLE == sentinel ]]; then
        if [[ -L $SENTINEL ]]; then
            case $(readlink -- "$SENTINEL") in
                redis-server|./redis-server|"$SERVER") ;;
                *) setup_die 'redis-sentinel must resolve directly to the installed redis-server.' ;;
            esac
        fi
        [[ -x $SENTINEL && $SENTINEL -ef $SERVER && $(stat -c '%u' -- "$SENTINEL") == 0 ]] ||
            setup_die 'redis-sentinel must resolve to the installed redis-server.'
        reported=$("$SENTINEL" --version 2>/dev/null) || setup_die 'Cannot read Redis Sentinel version.'
        [[ $reported =~ $version_pattern &&
            ${BASH_REMATCH[2]} == "$VERSION" ]] || setup_die 'Redis Sentinel version differs from redis-server.'
    fi
    local template_major=$MAJOR
    case $MAJOR in 7|8) template_major=7_v8 ;; esac
    setup_root_path "$TEMPLATE_ROOT" directory && setup_root_path "$TEMPLATE_ROOT/redis" directory &&
        setup_root_path "$TEMPLATE_ROOT/redis/redis_v$template_major.conf" file ||
        setup_die "No trusted Redis configuration template for installed major version $MAJOR."
}

# Validate numeric literals once. Keys are for comparisons only, never configuration.
setup_ip_key() {
    local ip=$1 octet='(0|[1-9][0-9]{0,2})' a b c d part tail key=''
    local -a left=() right=()
    (( ${#ip} <= 45 )) || return 1
    if [[ $ip == *.* ]]; then
        tail=${ip##*:}
        [[ $tail =~ ^$octet\.$octet\.$octet\.$octet$ ]] || return 1
        IFS=. read -r a b c d <<< "$tail"
        (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
        if [[ $ip == "$tail" ]]; then printf '%s' "$ip"; return; fi
        # An embedded IPv4 suffix occupies the final two IPv6 groups.
        printf -v ip '%s:%02x%02x:%02x%02x' "${ip%:*}" "$a" "$b" "$c" "$d"
    fi
    [[ $ip == *:* && $ip =~ ^[0-9a-fA-F:]+$ && $ip != *:::* ]] || return 1
    IFS=: read -ra left <<< "${ip%%::*}"
    if [[ $ip == *::* ]]; then
        tail=${ip#*::}
        [[ $tail != *::* && $tail != *: ]] || return 1
        IFS=: read -ra right <<< "$tail"
        (( ${#left[@]} + ${#right[@]} < 8 )) || return 1
        while (( ${#left[@]} + ${#right[@]} < 8 )); do left+=(0); done
    else
        [[ $ip != *: && ${#left[@]} == 8 ]] || return 1
    fi
    for part in "${left[@]}" "${right[@]}"; do
        [[ $part =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        printf -v key '%s%04x' "$key" "0x$part"
    done
    case $key in
        00000000000000000000000000000000) printf '::' ;;
        00000000000000000000000000000001) printf '::1' ;;
        00000000000000000000ffff*) # IPv4-mapped IPv6
            printf '%d.%d.%d.%d' "0x${key:24:2}" "0x${key:26:2}" "0x${key:28:2}" "0x${key:30:2}" ;;
        *) printf '%s' "$key" ;;
    esac
}

setup_hostname() {
    local host=${1%.} label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?' number='(0[xX][0-9a-fA-F]+|[0-9]+)'
    # Reject ambiguous numeric forms such as 127.1, 0177.0.0.1 and 0x0.
    [[ ${#host} -le 253 && $host =~ ^$label(\.$label)*$ && ! $host =~ ^$number(\.$number)*$ ]]
}

setup_loopback() { [[ $1 == 127.* || $1 == ::1 || $1 == localhost ]]; }

setup_password() {
    set +x
    local file=$1 directory working_dir value='' size mode pattern='^[A-Za-z0-9._~!@%+=:,-]+$'
    if [[ $file != /* ]]; then
        working_dir=$(pwd -P) || setup_die 'Cannot resolve the working directory for the password file.'
        file=${working_dir%/}/$file
    fi
    [[ $file != *//* && $file != */../* && $file != */.. && $file != */ ]] ||
        setup_die 'Use a direct password file path without .. or repeated slashes.'

    # Check lexical ancestors, since resolving symlinks first would hide them.
    directory=${file%/*}
    while :; do
        directory=${directory:-/}
        setup_root_path "$directory" directory ||
            setup_die 'Password file parents must be real root-owned directories without group or other writes. Use a protected path such as /run/redis-bootstrap.'
        [[ $directory != / ]] || break
        directory=${directory%/*}
    done
    setup_root_path "$file" file ||
        setup_die 'Password file must be a root-owned regular file, with no symlink.'
    read -r size mode < <(stat -c '%s %a' -- "$file") || setup_die 'Cannot inspect the password file.'
    (( (8#$mode & 077) == 0 )) && [[ -r $file ]] || setup_die 'Password file must be readable and private to root. Use mode 0600 or 0400.'
    [[ $size =~ ^[0-9]{1,3}$ ]] && (( size >= 1 && size <= 513 )) ||
        setup_die 'Password file must contain one line of 1 to 512 safe ASCII characters.'
    if IFS= read -r -d '' -n 514 value < "$file"; then
        setup_die 'Password file contains a NUL or exceeds the allowed length.'
    fi
    value=${value%$'\n'}
    [[ $value =~ $pattern ]] && (( ${#value} <= 512 )) ||
        setup_die 'Password file must contain one line of 1 to 512 safe ASCII characters.'
    printf '%s' "$value"
}

setup_acl_hash() (
    set +x
    local result
    result=$(sha256sum) || setup_die 'Cannot hash ACL credential.'
    [[ ${result%% *} =~ ^[a-f0-9]{64}$ ]] || setup_die 'Cannot hash ACL credential.'
    printf '#%s' "${result%% *}"
)

# The bounded application profile is for qualification. A production workload's
# explicit command and key/channel policy is a separate deployment input.
setup_check_prefix() {
    [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,46}$ ]] ||
        setup_die 'Expected --acl-prefix with 1-47 ASCII letters, digits, underscores or hyphens, starting with a letter or digit.'
}

setup_acl_users() (
    local prefix=$2
    setup_check_prefix "$prefix"
    set +x
    local client_rules peer_rules
    client_rules='+ping +client|setname +sentinel|get-master-addr-by-name +sentinel|masters +sentinel|slaves +sentinel|sentinels +subscribe +unsubscribe resetchannels &+sdown &-sdown &+switch-master &+sentinel'
    peer_rules='+ping +client|setname +sentinel|is-master-down-by-addr +publish resetchannels &__sentinel__:hello'
    case "$1" in
        redis)
            local app_hash replication_hash monitoring_hash ops_hash
            app_hash=$(printf '%s' "$app_password" | setup_acl_hash) || exit 1
            replication_hash=$(printf '%s' "$replication_password" | setup_acl_hash) || exit 1
            monitoring_hash=$(printf '%s' "$monitoring_password" | setup_acl_hash) || exit 1
            ops_hash=$(printf '%s' "$ops_password" | setup_acl_hash) || exit 1
            printf 'user default reset\n'
            printf 'user %s-app on %s resetkeys ~%s:synthetic:* resetchannels -@all +get +set +eval +role +info +ping +echo +client|setname\n' "$prefix" "$app_hash" "$prefix"
            printf 'user %s-repl on %s resetkeys resetchannels -@all +ping +replconf +psync\n' "$prefix" "$replication_hash"
            printf 'user %s-monitor on %s resetkeys resetchannels &__sentinel__:hello -@all +ping +info +role +publish +subscribe +multi +exec +slaveof +config|rewrite +client|setname +client|kill +script|kill\n' "$prefix" "$monitoring_hash"
            printf 'user redis-ops on %s ~* &* +@all\n' "$ops_hash"
            ;;
        sentinel|sentinel-open)
            local ops_hash
            ops_hash=$(printf '%s' "$ops_password" | setup_acl_hash) || exit 1
            if [[ $1 == sentinel ]]; then
                local client_hash peer_hash
                client_hash=$(printf '%s' "$sentinel_password" | setup_acl_hash) || exit 1
                peer_hash=$(printf '%s' "$peer_password" | setup_acl_hash) || exit 1
                printf 'user default reset\n'
                printf 'user %s-sentinel-client on %s resetkeys -@all %s\n' "$prefix" "$client_hash" "$client_rules"
                printf 'user %s-sentinel-peer on %s resetkeys -@all %s\n' "$prefix" "$peer_hash" "$peer_rules"
            else
                printf 'user default reset on nopass resetchannels -@all (%s) (%s)\n' "$client_rules" "$peer_rules"
            fi
            printf 'user sentinel-ops on %s ~* &* +@all\n' "$ops_hash"
            ;;
        *) setup_die 'Unknown ACL profile.' ;;
    esac
)

setup_acl_host_diagnostics() {
    local pattern
    IFS= read -r pattern </proc/sys/kernel/core_pattern && [[ -n $pattern && $pattern != '|'* ]] ||
        setup_die 'ACL activation requires verification that the host does not pipe core dumps to a collector.'
}

setup_acl_password() (
    set +x
    local value
    value=$(setup_password "$1") || exit 1
    [[ $value =~ ^[A-Za-z0-9_-]{22,512}$ ]] ||
        setup_die 'ACL credentials must use 22 to 512 URL-safe ASCII characters.'
    printf '%s' "$value"
)

setup_validate_auth() {
    local role=$1
    # The caller owns the local variables populated here. Keep legacy inference
    # intact and require explicit modes for named users.
    auth=${auth:-none}
    redis_auth=${redis_auth:-none}
    if [[ $role == redis ]]; then
        if [[ -z $auth_given && -n $password_file ]]; then auth=password; fi
        [[ -z $redis_auth_given && -z $redis_password_file && -z $sentinel_password_file && -z $peer_file ]] || setup_usage
        if [[ $auth == acl ]]; then
            [[ -z $password_file && -n $app_file && -n $replication_file && -n $monitoring_file && -n $ops_file ]] ||
                setup_die 'Redis ACL mode requires the application, replication, monitoring and operator password files.'
            app_password=$(setup_acl_password "$app_file") || exit 1
            replication_password=$(setup_acl_password "$replication_file") || exit 1
            monitoring_password=$(setup_acl_password "$monitoring_file") || exit 1
        else
            [[ -z $app_file && -z $replication_file && -z $monitoring_file && -z $ops_file ]] || setup_usage
            if [[ $auth == password ]]; then
                [[ -n $password_file ]] || setup_die 'Redis password mode requires --password-file.'
                redis_password=$(setup_password "$password_file") || exit 1
            else
                [[ -z $password_file ]] || setup_usage
            fi
        fi
    else
        [[ -z $password_file && -z $app_file && -z $replication_file && -z $monitoring_file ]] || setup_usage
        if [[ -z $auth_given && -n $sentinel_password_file ]]; then auth=password; fi
        if [[ -z $redis_auth_given && -n $redis_password_file ]]; then redis_auth=password; fi
        if [[ $auth == acl ]]; then
            [[ -n $sentinel_password_file && -n $peer_file && -n $ops_file ]] ||
                setup_die 'Sentinel ACL mode requires the client, peer and operator password files.'
            sentinel_password=$(setup_acl_password "$sentinel_password_file") || exit 1
            peer_password=$(setup_acl_password "$peer_file") || exit 1
        else
            [[ -z $peer_file ]] || setup_usage
            if [[ $auth == password ]]; then
                [[ -n $sentinel_password_file && -z $ops_file ]] || setup_usage
                sentinel_password=$(setup_password "$sentinel_password_file") || exit 1
            else
                [[ -z $sentinel_password_file ]] || setup_usage
                if [[ $redis_auth == acl ]]; then
                    [[ -n $auth_given && -n $ops_file ]] ||
                        setup_die 'ACL-monitored Redis with password-free Sentinel requires explicit --auth=none and an operator password file.'
                else
                    [[ -z $ops_file ]] || setup_usage
                fi
            fi
        fi
        # Redis 5.0.0 Sentinel also sends the monitor password to its peers.
        if [[ $auth != none || $redis_auth != none ]]; then
            [[ ! $VERSION =~ ^[0-4]\. && $VERSION != 5.0.0 ]] ||
                setup_die 'Sentinel credential options require Redis 5.0.1 or later.'
        fi
        case "$redis_auth" in
            acl)
                [[ -n $redis_password_file ]] || setup_usage
                monitoring_password=$(setup_acl_password "$redis_password_file") || exit 1 ;;
            password)
                [[ -n $redis_password_file ]] || setup_usage
                redis_password=$(setup_password "$redis_password_file") || exit 1 ;;
            none) [[ -z $redis_password_file ]] || setup_usage ;;
        esac
    fi
    if [[ -n $ops_file ]]; then ops_password=$(setup_acl_password "$ops_file") || exit 1; fi
    if [[ $auth == acl || $redis_auth == acl ]]; then
        local secret previous
        local -a used=()
        for secret in "$app_password" "$replication_password" "$monitoring_password" "$ops_password" "$peer_password" "$sentinel_password" "$redis_password"; do
            [[ -n $secret ]] || continue
            for previous in "${used[@]}"; do
                [[ $previous != "$secret" ]] || setup_die 'Authentication roles require distinct credentials.'
            done
            used+=("$secret")
        done
        acl_hardening=yes
    fi
}

# The same probe runs under either unit's dedicated service account. Redis and
# Sentinel can rewrite requirepass, so read the current config, not a copy.
setup_readiness_command() {
    local readiness_host=$1 command
    case $2 in
        0.0.0.0) readiness_host=127.0.0.1 ;;
        ::) readiness_host=::1 ;;
    esac
    command=$(cat <<'READINESS'
unset REDISCLI_AUTH FAKETTY FAKETTY_WITH_PROMPT;
PATH=/usr/sbin:/usr/bin:/sbin:/bin;
credentials=$(LC_ALL=C awk -v role="${5:-}" '
    function token(s) {
        if (s ~ /^".*"$/) s = substr(s, 2, length(s) - 2);
        return s;
    }
    function safe(s) {
        return s ~ /^[-A-Za-z0-9._~!@%+=:,]+$/ && length(s) <= 512;
    }
    tolower($1) == "user" { users[token($2)]++; }
    tolower($1) == "requirepass" {
        legacy = token($2);
        if (NF != 2 || (legacy != "" && !safe(legacy))) invalid = 1;
    }
    role == "redis" && tolower($1) == "masteruser" {
        user = token($2);
        if (NF != 2) invalid = 1;
    }
    role == "redis" && tolower($1) == "masterauth" {
        pass = token($2);
        if (NF != 2) invalid = 1;
    }
    role == "sentinel" && tolower($1) == "sentinel" {
        if (tolower($2) == "sentinel-user") {
            user = token($3);
            if (NF != 3) invalid = 1;
        }
        if (tolower($2) == "sentinel-pass") {
            pass = token($3);
            if (NF != 3) invalid = 1;
        }
    }
    END {
        if (invalid) exit 1;
        if (user != "") {
            suffix = role == "redis" ? "-repl" : "-sentinel-peer";
            prefix = substr(user, 1, length(user) - length(suffix));
            if (legacy != "" || prefix !~ /^[A-Za-z0-9][A-Za-z0-9_-]*$/ || length(prefix) > 47 ||
                user != prefix suffix || users[user] != 1 || !safe(pass)) exit 1;
            if (role == "redis" && (users[prefix "-app"] != 1 || users[prefix "-monitor"] != 1)) exit 1;
            if (role == "sentinel" && users[prefix "-sentinel-client"] != 1) exit 1;
            print user " " pass;
        } else {
            if (role == "sentinel" && pass != "") exit 1;
            if (legacy != "") print legacy;
        }
    }
' "$3") || exit 1;
expected=PONG;
if [ -n "$credentials" ]; then expected=$(printf "OK\nPONG"); fi;
while :; do
    if read -r pid < "$4" && ss -H -ltnp "sport = :$2" | grep -Fq "pid=$pid,"; then
        if response=$( {
            case "$credentials" in
                *" "*) printf "AUTH \"%s\" \"%s\"\n" "${credentials%% *}" "${credentials#* }" ;;
                ?*) printf "AUTH \"%s\"\n" "$credentials" ;;
            esac;
            printf "PING\n";
        } |
            /usr/bin/timeout 2 /usr/local/bin/redis-cli --raw -h "$1" -p "$2" 2>/dev/null) &&
            [ "$response" = "$expected" ]; then exit 0; fi;
    fi;
    sleep 1;
done
READINESS
    )
    # ExecStartPost parses systemd quotes, specifiers and variables before sh.
    command=${command//\\/\\\\}
    command=${command//\"/\\\"}
    command=${command//\$/\$\$}
    command=${command//%/%%}
    command=${command//$'\n'/$' \\\n'}
    printf 'ExecStartPost=/bin/sh -c "%s" readiness %s %s %s /run/%s/%s.pid %s\n' \
        "$command" "$readiness_host" "$PORT" "$CONFIG" "$NAME" "$ROLE" "$ROLE"
}

setup_render_service() {
    local template=$1 bind=$2 bind_key=$3 master_key=$4 line
    while IFS= read -r line; do
        case "$line" in
            '[Service]')
                printf '%s\n' "$line"
                if [[ ${acl_hardening:-no} == yes ]]; then printf 'LimitCORE=0\n'; fi
                ;;
            '${NETWORK_ONLINE}')
                if { [[ $bind_key != 0.0.0.0 && $bind_key != :: ]] && ! setup_loopback "$bind_key"; } ||
                    { [[ -n $master_key ]] && ! setup_loopback "$master_key"; }; then
                    printf 'Wants=network-online.target\nAfter=network-online.target\n'
                fi
                ;;
            'ExecStartPost=${READINESS_CHECK}') setup_readiness_command "$bind" "$bind_key" ;;
            *) printf '%s\n' "${line//\$\{PORT\}/$PORT}" ;;
        esac
    done < "$template"
}

# Redis uses decimal k/m/g and binary kb/mb/gb. Bound the digits before Bash arithmetic.
setup_memory_bytes() {
    local amount factor
    [[ ${1,,} =~ ^0*([1-9][0-9]{0,18})(b|[kmg]b?)?$ ]] ||
        setup_die 'Expected a positive --maxmemory size in bytes or b, k, kb, m, mb, g, gb.'
    amount=${BASH_REMATCH[1]}
    case ${BASH_REMATCH[2]} in
        ''|b) factor=1 ;;
        k) factor=1000 ;; kb) factor=1024 ;;
        m) factor=1000000 ;; mb) factor=1048576 ;;
        g) factor=1000000000 ;; gb) factor=1073741824 ;;
    esac
    [[ ${#amount} -lt 19 || $amount < 9223372036854775808 ]] &&
        (( amount <= 9223372036854775807 / factor )) || setup_die 'Memory size overflows the supported byte range.'
    printf '%s\n' "$((amount * factor))"
}

setup_fresh_memory() {
    local kib total limit
    kib=$(awk '$1 == "MemTotal:" {
        if (++seen > 1 || NF != 3 || $2 !~ /^[1-9][0-9]*$/ || $3 != "kB") exit 1
        print $2
    } END { if (seen != 1) exit 1 }') || setup_die 'Cannot determine MemTotal from /proc/meminfo.'
    total=$(setup_memory_bytes "${kib}kb") || setup_die 'MemTotal exceeds the supported range.'
    # Divide first and restore the remainder to avoid overflowing the intermediate product.
    limit=$((total / 10 * 7 + total % 10 * 7 / 10))
    if [[ -n $1 ]]; then
        if (( $1 > total )); then
            printf '%s\n' 'WARNING: --maxmemory exceeds physical RAM.' >&2
        elif (( $1 > limit )); then
            printf '%s\n' 'WARNING: --maxmemory leaves less than 30% nominal headroom.' >&2
        fi
        limit=$1
    fi
    printf '%s\n' "$limit"
}

setup_render() {
    set +x
    local destination=$1
    shift
    local bind=0.0.0.0 protected_mode=no group='' master_ip='' master_port='' replica=''
    local bind_key master_key='' sentinel_settings=''
    local password_file='' redis_password_file='' sentinel_password_file='' persistence='' option
    local redis_password='' sentinel_password='' save_policy='' template maxmemory=''
    local acl_prefix='' auth='' redis_auth='' auth_given='' redis_auth_given='' acl_hardening=no
    local app_file='' replication_file='' monitoring_file='' ops_file='' peer_file=''
    local app_password='' replication_password='' monitoring_password='' ops_password='' peer_password=''
    local -A seen=()
    local service_template=$TEMPLATE_ROOT/$ROLE/$ROLE.service

    if [[ $ROLE == sentinel ]]; then
        (( $# >= 3 )) || setup_usage
        group=$1 master_ip=$2 master_port=$3
        shift 3
        [[ $group =~ ^[A-Za-z0-9_.-]+$ ]] || setup_die 'Invalid Sentinel master group.'
        setup_port "$master_port"
    elif (( $# )) && [[ $1 != --* ]]; then
        local appendix_pattern='^(slaveof|replicaof)[[:blank:]]+([^[:space:]]+)[[:blank:]]+([^[:space:]]+)$'
        if [[ -n $1 ]]; then
            [[ $1 =~ $appendix_pattern ]] || setup_die 'Redis positional directive must be slaveof or replicaof HOST PORT.'
            master_ip=${BASH_REMATCH[2]} master_port=${BASH_REMATCH[3]}
            setup_port "$master_port"
            replica=replicaof
            [[ $MAJOR != 5 ]] || replica=slaveof
        fi
        shift
    fi
    while (( $# )); do
        option=$1
        shift
        local option_name=${option%%=*}
        [[ ! ${seen[$option_name]+seen} ]] || setup_die "Specify $option_name only once."
        seen[$option_name]=1
        case "$option" in
            --acl-prefix)
                setup_check_prefix "${1:-}"
                acl_prefix=$1
                shift ;;
            --maxmemory)
                [[ $ROLE == redis && ( $MAJOR == 7 || $MAJOR == 8 ) ]] ||
                    setup_die '--maxmemory requires Redis v7 or v8.'
                (( $# )) || setup_die 'Missing --maxmemory size.'
                maxmemory=$(setup_memory_bytes "$1") || exit 1
                shift ;;
            --bind|--password-file|--redis-password-file|--sentinel-password-file)
                (( $# )) && [[ -n $1 && $1 != --* ]] || setup_usage
                case "$option:$ROLE" in
                    --bind:*) bind=$1 ;;
                    --password-file:redis)
                        [[ -z $password_file ]] || setup_die 'Specify --password-file only once.'
                        password_file=$1 ;;
                    --redis-password-file:sentinel)
                        [[ -z $redis_password_file ]] || setup_die 'Specify --redis-password-file only once.'
                        redis_password_file=$1 ;;
                    --sentinel-password-file:sentinel)
                        [[ -z $sentinel_password_file ]] || setup_die 'Specify --sentinel-password-file only once.'
                        sentinel_password_file=$1 ;;
                    *) setup_usage ;;
                esac
                shift ;;
            --app-password-file|--replication-password-file|--monitoring-password-file|--ops-password-file|--sentinel-peer-password-file)
                (( $# )) && [[ -n $1 && $1 != --* ]] || setup_usage
                case "$option:$ROLE" in
                    --app-password-file:redis) app_file=$1 ;;
                    --replication-password-file:redis) replication_file=$1 ;;
                    --monitoring-password-file:redis) monitoring_file=$1 ;;
                    --ops-password-file:*) ops_file=$1 ;;
                    --sentinel-peer-password-file:sentinel) peer_file=$1 ;;
                    *) setup_usage ;;
                esac
                shift ;;
            --auth=none|--auth=password|--auth=acl)
                auth=${option#*=} auth_given=yes ;;
            --redis-auth=none|--redis-auth=password|--redis-auth=acl)
                [[ $ROLE == sentinel ]] || setup_usage
                redis_auth=${option#*=} redis_auth_given=yes ;;
            --persistence=cache|--persistence=rdb)
                [[ $ROLE == redis ]] || setup_die 'Persistence selection applies only to Redis instances.'
                persistence=${option#*=} ;;
            --protected-mode|--protected-mode=*)
                case "$option" in
                    --protected-mode=yes|--protected-mode=no) protected_mode=${option#*=} ;;
                    *) setup_die 'Expected --protected-mode=yes or --protected-mode=no.' ;;
                esac ;;
            *) setup_usage ;;
        esac
    done
    bind_key=$(setup_ip_key "$bind") || setup_die 'Expected an IPv4 or IPv6 literal for --bind.'
    if [[ -n $master_port ]]; then
        if master_key=$(setup_ip_key "$master_ip"); then
            case $master_key in
                0.0.0.0|::|255.255.255.255|22[4-9].*|23[0-9].*|ff*)
                    setup_die 'Expected a concrete unicast upstream address.' ;;
            esac
        else
            setup_hostname "$master_ip" || setup_die 'Expected an upstream IP address or hostname.'
            master_key=hostname
            [[ ${master_ip,,} != localhost && ${master_ip,,} != localhost. ]] || master_key=localhost
            if [[ $ROLE == sentinel ]]; then
                local minor=${VERSION#*.}
                (( MAJOR > 6 || (MAJOR == 6 && ${minor%%.*} >= 2) )) ||
                    setup_die 'Sentinel hostname monitoring requires Redis 6.2 or later. Use a literal IP address.'
                # Preserve the name through Sentinel's first configuration rewrite.
                sentinel_settings='/^sentinel monitor /i sentinel resolve-hostnames yes\nsentinel announce-hostnames yes'
            fi
        fi
    fi
    if [[ $master_port == "$PORT" ]]; then
        if [[ $master_key == "$bind_key" ||
              ( $bind_key == 0.0.0.0 && $master_key == 127.* ) ||
              ( $bind_key == :: && $master_key == ::1 ) ]] ||
            { [[ $ROLE == sentinel ]] && setup_loopback "$master_key"; } ||
            { [[ $master_key == localhost ]] && { [[ $bind_key == 0.0.0.0 || $bind_key == :: ]] || setup_loopback "$bind_key"; }; }; then
            setup_die 'The upstream endpoint matches this instance.'
        fi
        local local_addresses prefix=''
        if [[ $bind_key == 0.0.0.0 && $master_key == *.* ]]; then
            prefix=$master_key/32
        elif [[ $bind_key == :: && $master_ip == *:* ]]; then
            prefix=$master_ip/128
        fi
        if [[ -n $prefix ]]; then
            local_addresses=$(ip -o address show to "$prefix") ||
                setup_die 'Cannot check local addresses for a same-port upstream.'
            [[ -z $local_addresses ]] || setup_die 'The upstream endpoint matches this instance.'
        fi
    fi
    if [[ $ROLE == redis ]]; then
        local template_major=$MAJOR
        case $MAJOR in 7|8) template_major=7_v8 ;; esac
        template=$TEMPLATE_ROOT/redis/redis_v$template_major.conf
    else
        template=$TEMPLATE_ROOT/sentinel/sentinel.conf
    fi
    setup_root_path "$TEMPLATE_ROOT/$ROLE" directory && setup_root_path "$template" file &&
        setup_root_path "$service_template" file || setup_die 'Instance configuration or service template is missing or unsafe.'

    if [[ $ROLE == redis ]]; then
        if grep -E '^[[:blank:]]*save[[:blank:]]+\$\{SAVE_POLICY\}[[:blank:]]*$' -- "$template" >/dev/null; then
            case "$persistence" in
                cache) save_policy='""' ;;
                rdb) save_policy='3600 1 300 100 60 10000' ;;
                *) setup_die "Fresh Redis v$MAJOR requires --persistence=cache or --persistence=rdb." ;;
            esac
        else
            [[ $? == 1 ]] || setup_die "Cannot inspect persistence support in $template."
            [[ -z $persistence ]] || setup_die "The Redis v$MAJOR template does not support --persistence."
        fi
    fi
    if [[ $MAJOR != 7 && $MAJOR != 8 ]]; then
        [[ $auth != acl && $redis_auth != acl && -z $app_file && -z $replication_file &&
           -z $monitoring_file && -z $ops_file && -z $peer_file ]] ||
            setup_die 'ACL provisioning requires Redis v7 or v8.'
    fi
    if [[ -n $acl_prefix && $auth != acl && $redis_auth != acl ]]; then
        setup_die '--acl-prefix requires --auth=acl or --redis-auth=acl.'
    fi
    acl_prefix=${acl_prefix:-redis}
    setup_validate_auth "$ROLE"

    setup_listener_port
    if [[ $ROLE == redis && ( $MAJOR == 7 || $MAJOR == 8 ) ]]; then
        maxmemory=$(setup_fresh_memory "$maxmemory" </proc/meminfo) || exit 1
    fi
    sed -e "$sentinel_settings" -e "s/\${PORT}/$PORT/g" -e "s/\${BIND}/$bind/g" \
        -e "s/\${MAXMEMORY}/$maxmemory/g" \
        -e "s/\${PROTECTED_MODE}/$protected_mode/g" \
        -e "s/\${SAVE_POLICY}/$save_policy/g" -e "s/\${MASTER_GROUP_NAME}/$group/g" \
        -e "s/\${MASTER_IP}/$master_ip/g" -e "s/\${MASTER_PORT}/$master_port/g" \
        -- "$template" > "$destination/$NAME.conf"
    setup_render_service "$service_template" "$bind" "$bind_key" "$master_key" > "$destination/$NAME.service"
    [[ -s $destination/$NAME.conf && -s $destination/$NAME.service ]] || setup_die 'Generated instance files are empty.'
    if grep -Eq '\$\{[A-Z_]+\}' -- "$destination/$NAME.conf" "$destination/$NAME.service"; then
        setup_die 'An instance template substitution is unresolved.'
    fi
    {
        printf '\n'
        if [[ $acl_hardening == yes ]]; then printf 'crash-log-enabled no\n'; fi
        if [[ $ROLE == redis ]]; then
            if [[ $auth == acl ]]; then
                setup_acl_users redis "$acl_prefix" || exit 1
                printf 'masteruser %s-repl\nmasterauth "%s"\n' "$acl_prefix" "$replication_password"
            elif [[ -n $redis_password ]]; then
                printf 'requirepass "%s"\nmasterauth "%s"\n' "$redis_password" "$redis_password"
            fi
            if [[ -n $replica ]]; then
                printf '%s %s %s\n' "$replica" "$master_ip" "$master_port"
            fi
        else
            if [[ $redis_auth == acl ]]; then
                printf 'sentinel auth-user %s %s-monitor\nsentinel auth-pass %s "%s"\n' "$group" "$acl_prefix" "$group" "$monitoring_password"
            elif [[ -n $redis_password ]]; then
                printf 'sentinel auth-pass %s "%s"\n' "$group" "$redis_password"
            fi
            if [[ $auth == acl ]]; then
                setup_acl_users sentinel "$acl_prefix" || exit 1
                printf 'sentinel sentinel-user %s-sentinel-peer\nsentinel sentinel-pass "%s"\n' "$acl_prefix" "$peer_password"
            elif [[ -n $sentinel_password ]]; then
                printf 'requirepass "%s"\n' "$sentinel_password"
            elif [[ $redis_auth == acl ]]; then
                setup_acl_users sentinel-open "$acl_prefix" || exit 1
            fi
        fi
    } >> "$destination/$NAME.conf"
}

setup_cleanup_stage() {
    if [[ -n ${STAGE:-} ]]; then rm -rf -- "$STAGE"; fi
}

setup_publish() {
    mv -Tn -- "$1" "$2"
    if setup_exists "$1"; then setup_die 'A destination appeared during publication. Existing state was preserved.'; fi
}

setup_generate() {
    setup_init "$1"
    shift
    (( $# )) || setup_usage
    setup_paths "$1"
    shift
    setup_lock
    setup_version
    local output_root=$SCRIPT_DIR/../generated
    if ! setup_exists "$output_root"; then
        mkdir -m 0700 -- "$output_root"
    fi
    setup_root_path "$output_root" directory || setup_die 'The generated directory must be root-owned and protected.'
    if setup_exists "$output_root/$NAME"; then setup_die 'Generated instance directory already exists.'; fi
    STAGE=$(mktemp -d -- "$output_root/.stage.XXXXXXXX")
    trap setup_cleanup_stage EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    setup_render "$STAGE" "$@"
    setup_publish "$STAGE" "$output_root/$NAME"
    printf '%s\n' "$output_root/$NAME"
    STAGE=''
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    setup_generate redis "$@"
fi
