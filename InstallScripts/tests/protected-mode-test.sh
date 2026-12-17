#!/bin/bash -p
case $- in
    *p*) ;;
    *) exec /bin/bash -p "$0" "$@" ;;
esac
set -euo pipefail

project=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
source "$project/scripts/gen-redis-settings.sh"

# Exercise the shared renderer without root, installed binaries, or systemd.
# Substitute Linux file ownership and permissions, while testing the real path
# checks, file types, symlinks, and password parsing against synthetic files.
TEMPLATE_ROOT=$project/templates
STATE_ROOT=/opt/redis LOG_ROOT=/var/log/redis UNIT_ROOT=/etc/systemd/system
META_ROOT=$STATE_ROOT/.redis-setup
setup_listener_port() { :; }

umask 077
work=$(mktemp -d)
work=$(cd -- "$work" && pwd -P)
cleanup() {
    rm -f -- "$work"/{redis,sentinel}_3001.{conf,service} "$work"/{link,link.pass,probe.pid} \
        "$work"/protected/files/{redis,sentinel,app,repl,monitor,redis-ops,sentinel-client,sentinel-peer,sentinel-ops}.pass
    local name directory
    for name in redis_3001 sentinel_30001; do
        directory=$work/lifecycle/$name
        [[ -d $directory ]] || continue
        rm -f -- "$directory"/{expected.conf,expected.service,"$name.service","$name.log"} \
            "$directory/state/$name"/{"$name.conf",retained.db} \
            "$directory/state/.redis-setup/$name"/{version,unit.service,pending-start}
        if [[ -d $directory/state/$name ]]; then rmdir -- "$directory/state/$name"; fi
        if [[ -d $directory/state/.redis-setup/$name ]]; then rmdir -- "$directory/state/.redis-setup/$name"; fi
        rmdir -- "$directory/state/.redis-setup" "$directory/state" "$directory"
    done
    if [[ -d $work/lifecycle ]]; then rmdir -- "$work/lifecycle"; fi
    rmdir -- "$work/protected/files" "$work/protected" "$work"
}
trap cleanup EXIT
mkdir -p -- "$work/protected/files"
redis_pass=$work/protected/files/redis.pass
sentinel_pass=$work/protected/files/sentinel.pass
printf '%s\n' 'synthetic-redis-test-password' > "$redis_pass"
printf '%s\n' 'synthetic-sentinel-test-password' > "$sentinel_pass"
writable_path='' unowned_path='' public_file='' local_ipv4=''

stat() {
    local path=$4 owner=0 mode=755
    [[ $path != "$unowned_path" ]] || owner=1000
    [[ $path != "$writable_path" ]] || mode=775
    case "$path" in "$work/protected/files/"*.pass) mode=600 ;; esac
    [[ $path != "$public_file" ]] || mode=640
    case $2 in
        '%u %a') printf '%s %s\n' "$owner" "$mode" ;;
        '%s %a') printf '%s %s\n' "$(command stat -c %s -- "$path")" "$mode" ;;
        *) command stat "$@" ;;
    esac
}

ip() { printf '%s' "$local_ipv4"; }

expect_rejected() {
    local diagnostic=$1 output
    shift
    if output=$( (setup_render "$work" "$@") 2>&1); then
        printf 'Expected rendering to fail for %s\n' "$*" >&2
        return 1
    fi
    [[ $output == *"$diagnostic"* ]] || {
        printf 'Expected diagnostic: %s\n' "$diagnostic" >&2
        return 1
    }
}

expect_no_auth() {
    if grep -Eq '^(requirepass|masterauth|sentinel auth-pass) ' "$config"; then
        printf 'Unexpected authentication directive for %s.\n' "$NAME" >&2
        return 1
    fi
}

# Run the rendered probe's shell body with only host commands substituted.
# systemd's unit parsing, process administration and timeouts need Linux.
probe_status() (
    local host=$1 credential=$2 scenario=$3 username=${4:-} retries=0 probe
    printf '731\n' > "$work/probe.pid"
    probe=$(sed -n '/^    command=$(cat <<.READINESS.$/,/^READINESS$/p' "$project/scripts/gen-redis-settings.sh" |
        sed '1d;$d;s|/usr/bin/timeout|probe_client|')
    [[ -n $probe ]] || exit 91
    ss() {
        [[ $* == "-H -ltnp sport = :$PORT" ]] || exit 92
        if [[ $scenario == wrong-listener ]]; then
            printf 'LISTEN users:(("redis",pid=7310,fd=6))\n'
        else
            printf 'LISTEN users:(("redis",pid=731,fd=6))\n'
        fi
    }
    probe_client() {
        local command expected_auth
        [[ $* == "2 /usr/local/bin/redis-cli --raw -h $host -p $PORT" && ! -v REDISCLI_AUTH ]] || exit 93
        if [[ -n $credential ]]; then
            expected_auth=AUTH
            if [[ -n $username ]]; then expected_auth+=" \"$username\""; fi
            expected_auth+=" \"$credential\""
            IFS= read -r command && [[ $command == "$expected_auth" ]] || exit 94
        fi
        IFS= read -r command && [[ $command == PING ]] || exit 95
        if IFS= read -r command; then exit 96; fi
        case $scenario in
            wrong-password) printf 'WRONGPASS invalid password\nNOAUTH Authentication required.\n' ;;
            no-auth) printf 'NOAUTH Authentication required.\n' ;;
            *)
                if [[ -n $credential ]]; then printf 'OK\n'; fi
                if [[ $scenario == loading && $retries == 0 ]]; then
                    printf 'LOADING Redis is loading the dataset\n'
                else
                    printf 'PONG\n'
                fi ;;
        esac
    }
    sleep() {
        [[ $1 == 1 ]] || exit 97
        if [[ $scenario == loading && $retries == 0 ]]; then
            retries=1
        else
            exit 17
        fi
    }
    REDISCLI_AUTH=synthetic-environment-value
    set -- "$host" "$PORT" "$config" "$work/probe.pid" "$ROLE"
    source /dev/stdin <<< "$probe"
)

expect_probe_status() {
    local expected=$1 status=0
    shift
    probe_status "$@" || status=$?
    [[ $status == "$expected" ]] || {
        printf 'Expected readiness status %s for %s, got %s.\n' "$expected" "${@: -1}" "$status" >&2
        return 1
    }
}

ROLE=redis
setup_paths 3001
config=$work/redis_3001.conf
[[ $(setup_fresh_memory '' <<< $'MemTotal: 2097152 kB\nMemAvailable: 1 kB\nSwapTotal: 10 kB') == 1503238553 ]]
[[ $(setup_fresh_memory '' <<< 'MemTotal: 1 kB') == 716 ]]
for invalid in '' 'MemTotal: 0 kB' 'MemTotal: x kB' 'MemTotal: 2 MB' 'MemTotal: 9007199254740992 kB' \
        $'MemTotal: 1 kB\nMemTotal: 2 kB'; do
    if (setup_fresh_memory '' <<< "$invalid") >/dev/null 2>&1; then exit 1; fi
done
[[ $(setup_fresh_memory 717 <<< 'MemTotal: 1 kB' 2>&1) == *'30%'*$'\n717' ]]
[[ $(setup_fresh_memory 1025 <<< 'MemTotal: 1 kB' 2>&1) == *'exceeds physical RAM'*$'\n1025' ]]
[[ $(setup_memory_bytes 4G) == 4000000000 && $(setup_memory_bytes 4096MB) == 4294967296 ]]
[[ $(setup_memory_bytes 001024b) == 1024 && $(setup_memory_bytes 9223372036854775807) == 9223372036854775807 ]]
physical_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
for MAJOR in 5 6 7 8; do
    VERSION=$MAJOR.0.1
    args=()
    case $MAJOR in 7|8) args+=(--persistence=cache) ;; esac
    setup_render "$work" "${args[@]}"
    if (( MAJOR >= 7 )); then
        grep -Fxq "maxmemory $((physical_kib * 1024 * 7 / 10))" "$config"
        grep -Fxq 'maxmemory-policy volatile-ttl' "$config"
        for mode in cache rdb; do
            setup_render "$work" "--persistence=$mode" --maxmemory 512mb
            grep -Fxq 'maxmemory 536870912' "$config"
            setup_render "$work" --bind 0.0.0.0 --maxmemory 4gb "--persistence=$mode"
            grep -Fxq 'maxmemory 4294967296' "$config"
        done
        for invalid in '' 0 0kb -1 1.2gb 70% 1tb '1+1' $'4gb\nport 0' '4 gb' '4gb ' 1GiB; do
            expect_rejected 'positive --maxmemory' --persistence=cache --maxmemory "$invalid"
        done
        expect_rejected 'Missing --maxmemory' --persistence=cache --maxmemory
        expect_rejected 'only once' --persistence=cache --maxmemory 1gb --maxmemory 1gb
        expect_rejected 'overflows' --persistence=cache --maxmemory 8589934592gb
        expect_rejected 'overflows' --persistence=cache --maxmemory 9223372036854775808
    else
        grep -Fxq 'maxmemory 16gb' "$config"
        expect_rejected 'requires Redis v7 or v8' --maxmemory 1gb
    fi
    grep -qx 'bind 0.0.0.0' "$config"
    grep -qx 'protected-mode no' "$config"
    grep -qx 'appendonly no' "$config"
    expect_no_auth
    for choice in default yes no; do
        options=("${args[@]}")
        mode=no
        if [[ $choice != default ]]; then
            mode=$choice
            options+=("--protected-mode=$mode")
        fi
        setup_render "$work" "${options[@]}" --bind 127.0.0.1
        [[ $(grep '^protected-mode ' "$config") == "protected-mode $mode" ]]
        grep -qx 'bind 127.0.0.1' "$config"
        expect_no_auth
    done

    for invalid in --protected-mode --protected-mode= --protected-mode=YES --protected-mode=maybe; do
        expect_rejected 'Expected --protected-mode=yes or --protected-mode=no.' "${args[@]}" --bind 127.0.0.1 "$invalid"
    done
    for mode in yes no; do
        for bind in 0.0.0.0 10.0.0.5; do
            setup_render "$work" "${args[@]}" "--protected-mode=$mode" --bind "$bind"
            grep -qx "bind $bind" "$config"
            grep -qx "protected-mode $mode" "$config"
            expect_no_auth
        done

        setup_render "$work" "${args[@]}" "--protected-mode=$mode" --password-file "$redis_pass"
        grep -qx 'bind 0.0.0.0' "$config"
        grep -qx 'requirepass "synthetic-redis-test-password"' "$config"
        grep -qx 'masterauth "synthetic-redis-test-password"' "$config"
        grep -q ' readiness 127.0.0.1 3001 ' "$work/redis_3001.service"
        if grep -q '^Wants=network-online.target' "$work/redis_3001.service"; then exit 1; fi
        setup_render "$work" "${args[@]}" "--protected-mode=$mode" --bind 10.0.0.5 --password-file "$redis_pass"
        grep -qx 'bind 10.0.0.5' "$config"
        grep -q ' readiness 10.0.0.5 3001 ' "$work/redis_3001.service"
        grep -qx 'Wants=network-online.target' "$work/redis_3001.service"
        grep -qx "protected-mode $mode" "$config"
    done
    for bind in :: 0:0:0:0:0:0:0:0 192.0.2.21 2001:DB8::21; do
        setup_render "$work" "${args[@]}" --bind "$bind"
        grep -Fxq "bind $bind" "$config"
        readiness_host=$bind
        case $bind in ::|0:0:0:0:0:0:0:0) readiness_host=::1 ;; esac
        grep -Fq " readiness $readiness_host 3001 " "$work/redis_3001.service"
    done
    for invalid in '*' localhost cache.internal 999.0.0.1 2001:db8:::1 '::1%p' '127.0.0.1 ::1'; do
        expect_rejected 'IPv4 or IPv6 literal' "${args[@]}" --bind "$invalid"
    done
    directive=replicaof
    [[ $MAJOR != 5 ]] || directive=slaveof
    for spelling in slaveof replicaof; do
        for upstream in primary redis-primary.internal Primary.Example. 127.cache.example 192.0.2.11 2001:db8::11; do
            setup_render "$work" "$spelling $upstream 3001" "${args[@]}" --bind 0.0.0.0
            grep -Fxq "$directive $upstream 3001" "$config"
            grep -Fxq 'Wants=network-online.target' "$work/redis_3001.service"
        done
    done
    expect_rejected 'unicast upstream' 'replicaof 0.0.0.0 3002' "${args[@]}" --password-file "$redis_pass"
    expect_rejected 'upstream endpoint matches' 'replicaof fd00:0:0:0:0:0:0:1 3001' "${args[@]}" --bind FD00::1
    setup_render "$work" 'replicaof fd00::2 3001' "${args[@]}" --bind fd00::1
    expect_rejected 'upstream endpoint matches' 'replicaof 127.0.0.1 3001' "${args[@]}" --password-file "$redis_pass"
    setup_render "$work" 'replicaof 10.0.0.6 3001' "${args[@]}"
    expect_no_auth
    case $MAJOR in
        5) grep -qx 'slaveof 10.0.0.6 3001' "$config" ;;
        *) grep -qx 'replicaof 10.0.0.6 3001' "$config" ;;
    esac
    grep -qx 'Wants=network-online.target' "$work/redis_3001.service"
    local_ipv4='synthetic matching local address'
    expect_rejected 'upstream endpoint matches' 'replicaof 10.0.0.6 3001' "${args[@]}" --password-file "$redis_pass"
    expect_rejected 'upstream endpoint matches' 'replicaof 2001:db8::2 3001' "${args[@]}" --bind ::
    # A name on the listener port must never enter the local IP query.
    setup_render "$work" 'slaveof redis-primary.internal 3001' "${args[@]}"
    local_ipv4=''
    case $MAJOR in
        5|6)
            if grep -q '^save ' "$config"; then exit 1; fi
            expect_rejected 'does not support --persistence' --persistence=cache ;;
        7|8)
            grep -Fqx 'save ""' "$config"
            setup_render "$work" --persistence=rdb --bind 0.0.0.0 --password-file "$redis_pass"
            grep -qx 'save 3600 1 300 100 60 10000' "$config"
            grep -qx 'appendonly no' "$config"
            expect_rejected 'requires --persistence' --bind 127.0.0.1 ;;
    esac
    printf 'Redis %s binding, authentication, protected-mode and persistence checks passed.\n' "$MAJOR"
done

MAJOR=8 VERSION=8.0.1
for invalid in :: 0:0:0:0:0:0:0:0 ::ffff:0.0.0.0 ::ffff:0:0 255.255.255.255 224.0.0.1 ff02::1; do
    expect_rejected 'unicast upstream' "replicaof $invalid 3002" --persistence=cache
done
for invalid in '*' '::*' 0 0.0 0x0 127.1 0177.0.0.1 0x7f.0.0.1 999.0.0.1 1.2.3.4. 2001:db8::1::2 \
    1:2:3:4:5:6:7:8:9 ::ffff:256.0.0.1 '[::1]' 'host:3001' -bad bad- a..b 'bad#name' 'x&y' 'x/y' \
    'a"b' 'a\b' '$(true)' '%i' "$(printf '%064d' 0).example"; do
    expect_rejected 'upstream IP address or hostname' "slaveof $invalid 3002" --persistence=cache
done
expect_rejected 'positional directive' $'slaveof host 3001\nsave ""' --persistence=cache
expect_rejected 'Ports must' 'replicaof host 65536' --persistence=cache
expect_rejected 'upstream endpoint matches' 'replicaof Localhost. 3001' --persistence=cache
expect_rejected 'upstream endpoint matches' 'slaveof ::ffff:7f00:1 3001' --persistence=cache
expect_rejected 'upstream endpoint matches' 'replicaof 0:0:0:0:0:0:0:1 3001' --persistence=cache --bind ::
expect_rejected 'upstream endpoint matches' 'replicaof 2001:db8::c000:201 3001' --persistence=cache --bind 2001:DB8::192.0.2.1
setup_render "$work" 'replicaof ::1 3001' --bind 0.0.0.0 --persistence=cache
setup_render "$work" 'replicaof 127.0.0.1 3001' --bind :: --persistence=cache
printf 'PASS upstream spelling, numeric ambiguity, injection and same-port checks\n'
expect_rejected 'root-owned regular file' --persistence=cache --password-file "$work/protected/files/missing.pass"
expect_rejected 'Specify --password-file only once.' --persistence=cache \
    --password-file "$work/protected/files/missing.pass" --password-file "$redis_pass"
expect_rejected 'root-owned regular file' --persistence=cache --password-file "$work/protected/files"
writable_path=$work/protected
expect_rejected 'Password file parents must be' --persistence=cache --password-file "$redis_pass"
writable_path=''
unowned_path=$work/protected
expect_rejected 'Password file parents must be' --persistence=cache --password-file "$redis_pass"
unowned_path=$redis_pass
expect_rejected 'Password file must be a root-owned regular file' --persistence=cache --password-file "$redis_pass"
unowned_path=''
public_file=$redis_pass
expect_rejected 'must be readable and private to root' --persistence=cache --password-file "$redis_pass"
public_file=''
expect_rejected 'Use a direct password file path' --persistence=cache --password-file "$work/protected/files/../files/redis.pass"
ln -s -- "$work/protected" "$work/link"
ln -s -- "$redis_pass" "$work/link.pass"
expect_rejected 'Password file parents must be' --persistence=cache --password-file "$work/link/files/redis.pass"
expect_rejected 'with no symlink' --persistence=cache --password-file "$work/link.pass"
printf 'one\ntwo\n' > "$redis_pass"
expect_rejected 'one line of 1 to 512 safe ASCII characters' --persistence=cache --password-file "$redis_pass"
printf '%s\n' 'synthetic-redis-test-password' > "$redis_pass"
(
    cd -- "$work/protected/files"
    setup_render "$work" --persistence=cache --password-file redis.pass
)
(
    cd /
    setup_render "$work" --persistence=cache --password-file "${redis_pass#/}"
)
printf 'Credential file ownership, permissions, paths and symlink checks passed.\n'

ROLE=sentinel
setup_paths 3001
expect_rejected 'requires Redis v7 or v8' MyRedisHA 127.0.0.1 3002 --maxmemory 1gb
config=$work/sentinel_3001.conf unit=$work/sentinel_3001.service
for invalid in 0.0.0.0 :: ::ffff:0:0; do
    expect_rejected 'unicast upstream' MyRedisHA "$invalid" 3002
done
for invalid in '' '*' 'bad name' $'host\rsave' $'host\nrequirepass x' 'cache&bad' 'host/1' 0x0 0000; do
    expect_rejected 'upstream IP address or hostname' MyRedisHA "$invalid" 3002
done
expect_rejected 'upstream endpoint matches' MyRedisHA localhost 3001
expect_rejected 'Ports must' MyRedisHA redis-primary.internal 0
local_monitor=(MyRedisHA 127.0.0.1 3002)
remote_monitor=(MyRedisHA 10.0.0.6 3002)
setup_render "$work" "${local_monitor[@]}"
grep -qx 'bind 0.0.0.0' "$config"
grep -qx 'protected-mode no' "$config"
expect_no_auth
grep -q ' readiness 127.0.0.1 3001 ' "$unit"
if grep -q '^Wants=network-online.target' "$unit"; then exit 1; fi
for bind in 0.0.0.0 127.0.0.1 10.0.0.5; do
    for mode in yes no; do
        setup_render "$work" "${remote_monitor[@]}" --bind "$bind" "--protected-mode=$mode"
        grep -qx "bind $bind" "$config"
        grep -qx "protected-mode $mode" "$config"
        grep -qx 'sentinel monitor MyRedisHA 10.0.0.6 3002 2' "$config"
        expect_no_auth
        readiness_host=$bind
        [[ $bind != 0.0.0.0 ]] || readiness_host=127.0.0.1
        grep -Fq " readiness $readiness_host 3001 " "$unit"
        grep -qx 'Wants=network-online.target' "$unit"
    done
done
for invalid in --protected-mode --protected-mode= --protected-mode=YES --protected-mode=maybe; do
    expect_rejected 'Expected --protected-mode=yes or --protected-mode=no.' "${local_monitor[@]}" "$invalid"
done
for option in --redis-password-file --sentinel-password-file; do
    expect_rejected 'root-owned regular file' "${remote_monitor[@]}" "$option" "$work/protected/files/missing.pass"
done
public_file=$sentinel_pass
expect_rejected 'must be readable and private to root' "${remote_monitor[@]}" --sentinel-password-file "$sentinel_pass"
public_file=''

redis_auth=(--redis-password-file "$redis_pass")
sentinel_auth=(--sentinel-password-file "$sentinel_pass")
expect_rejected 'Specify --redis-password-file only once.' "${remote_monitor[@]}" \
    --redis-password-file "$work/protected/files/missing.pass" "${redis_auth[@]}"
expect_rejected 'Specify --sentinel-password-file only once.' "${remote_monitor[@]}" \
    --sentinel-password-file "$work/protected/files/missing.pass" "${sentinel_auth[@]}"
MAJOR=5 VERSION=5.0.0
setup_render "$work" "${remote_monitor[@]}"
expect_no_auth
expect_rejected 'require Redis 5.0.1 or later' "${remote_monitor[@]}" "${redis_auth[@]}"
expect_rejected 'require Redis 5.0.1 or later' "${remote_monitor[@]}" "${sentinel_auth[@]}"
for VERSION in 5.0.1 5.0.9 6.0.0 6.2.0 7.0.0 8.12.2; do
    MAJOR=${VERSION%%.*}
    for host in primary redis-primary.internal Primary.Example.; do
        case $VERSION in
            5.*|6.0.*) expect_rejected 'requires Redis 6.2' MyRedisHA "$host" 3002 ;;
            *)
                setup_render "$work" MyRedisHA "$host" 3002 --bind :: "${redis_auth[@]}"
                [[ $(grep '^sentinel ' "$config" | head -n 3) == \
                    $'sentinel resolve-hostnames yes\nsentinel announce-hostnames yes\nsentinel monitor MyRedisHA '"$host 3002 2" ]]
                grep -Fq ' readiness ::1 3001 ' "$unit"
                grep -Fxq 'sentinel auth-pass MyRedisHA "synthetic-redis-test-password"' "$config" ;;
        esac
    done
    setup_render "$work" MyRedisHA 2001:db8::11 3002 --bind 192.0.2.12
    grep -Fxq 'sentinel monitor MyRedisHA 2001:db8::11 3002 2' "$config"
    if grep -q 'hostnames' "$config"; then exit 1; fi
    setup_render "$work" "${remote_monitor[@]}" "${redis_auth[@]}"
    grep -qx 'sentinel auth-pass MyRedisHA "synthetic-redis-test-password"' "$config"
    if grep -q '^requirepass ' "$config"; then exit 1; fi
    setup_render "$work" "${remote_monitor[@]}" "${sentinel_auth[@]}"
    grep -qx 'requirepass "synthetic-sentinel-test-password"' "$config"
    if grep -q '^sentinel auth-pass ' "$config"; then exit 1; fi
    setup_render "$work" "${remote_monitor[@]}" "${redis_auth[@]}" "${sentinel_auth[@]}"
    grep -qx 'sentinel auth-pass MyRedisHA "synthetic-redis-test-password"' "$config"
    grep -qx 'requirepass "synthetic-sentinel-test-password"' "$config"
done
printf 'Sentinel binding, authentication and protected-mode checks passed.\n'

expect_probe_status 0 127.0.0.1 'synthetic-sentinel-test-password' ready
setup_render "$work" "${remote_monitor[@]}" "${redis_auth[@]}"
expect_probe_status 0 127.0.0.1 '' ready

ROLE=redis
setup_paths 3001
config=$work/redis_3001.conf unit=$work/redis_3001.service
grep -qx 'TimeoutStartSec=120' "$unit"
grep -qx 'TimeoutStartSec=120' "$work/sentinel_3001.service"
setup_render "$work" --persistence=cache --bind 10.0.0.5 --password-file "$redis_pass"
grep -Fq ' readiness 10.0.0.5 3001 ' "$unit"
expect_probe_status 0 10.0.0.5 'synthetic-redis-test-password' ready
expect_probe_status 0 10.0.0.5 'synthetic-redis-test-password' loading
expect_probe_status 17 10.0.0.5 'synthetic-redis-test-password' wrong-password
setup_render "$work" --persistence=cache
expect_probe_status 0 127.0.0.1 '' ready
expect_probe_status 17 127.0.0.1 '' no-auth
expect_probe_status 17 127.0.0.1 '' wrong-listener
printf 'Isolated readiness checks passed for both roles, including AUTH, LOADING and listener identity.\n'

check_acl_renderer() (
    local prefix version scenario kind digest redis_user sentinel_user redis_secret sentinel_secret
    local -a redis_mode sentinel_mode
    local dir=$work/protected/files
    for kind in app repl monitor redis-ops sentinel-client sentinel-peer sentinel-ops; do
        printf 'synthetic-%s-password-ACL-test\n' "$kind" > "$dir/$kind.pass"
    done
    for version in 7.2.17 8.12.2; do
        VERSION=$version MAJOR=${version%%.*}
        for scenario in A B C D E F G H I; do
            prefix=redis
            case $scenario in E|I) prefix=gb ;; F|H) prefix=orders ;; esac
            redis_mode=()
            sentinel_mode=()
            redis_user='' sentinel_user='' redis_secret='' sentinel_secret=''
            case $scenario in
                B|D|I)
                    redis_mode=(--auth=password --password-file "$redis_pass")
                    sentinel_mode=(--redis-auth=password --redis-password-file "$redis_pass")
                    redis_secret=synthetic-redis-test-password ;;
                E|G|H)
                    redis_mode=(--auth=acl --app-password-file "$dir/app.pass"
                        --replication-password-file "$dir/repl.pass" --monitoring-password-file "$dir/monitor.pass"
                        --ops-password-file "$dir/redis-ops.pass")
                    sentinel_mode=(--redis-auth=acl --redis-password-file "$dir/monitor.pass")
                    redis_user=$prefix-repl redis_secret=synthetic-repl-password-ACL-test ;;
            esac
            case $scenario in
                A|B) sentinel_mode+=(--auth=none) ;;
                C|D|H)
                    sentinel_mode+=(--auth=password --sentinel-password-file "$sentinel_pass")
                    sentinel_secret=synthetic-sentinel-test-password ;;
                E) sentinel_mode+=(--auth=none --ops-password-file "$dir/sentinel-ops.pass") ;;
                F|G|I)
                    sentinel_mode+=(--auth=acl --sentinel-password-file "$dir/sentinel-client.pass"
                        --sentinel-peer-password-file "$dir/sentinel-peer.pass" --ops-password-file "$dir/sentinel-ops.pass")
                    sentinel_user=$prefix-sentinel-peer sentinel_secret=synthetic-sentinel-peer-password-ACL-test ;;
            esac
            if [[ $prefix != redis ]]; then
                if [[ -n $redis_user ]]; then redis_mode+=(--acl-prefix "$prefix"); fi
                sentinel_mode+=(--acl-prefix "$prefix")
            fi
            ROLE=redis
            setup_paths 3001
            config=$work/redis_3001.conf
            setup_render "$work" --persistence=cache "${redis_mode[@]}"
            grep -Fqx 'save ""' "$config"
            if [[ -n $redis_user ]]; then
                grep -Fq "~$prefix:synthetic:* " "$config"
                if [[ $scenario == G ]]; then
                    for bad in '' -bad 'a b' 'bad*' 'x:y' 'x;id' $'x\ny' "$(printf '%048d' 0)"; do
                        if (setup_render "$work" --persistence=cache "${redis_mode[@]}" --acl-prefix "$bad") 2>/dev/null; then exit 1; fi
                    done
                    if (setup_render "$work" --persistence=cache "${redis_mode[@]}" --acl-prefix) 2>/dev/null; then exit 1; fi
                    if (setup_render "$work" --persistence=cache "${redis_mode[@]}" --acl-prefix gb --acl-prefix gb) 2>/dev/null; then exit 1; fi
                    if (setup_render "$work" --persistence=cache --acl-prefix gb) 2>/dev/null; then exit 1; fi
                fi
                digest=$(printf %s 'synthetic-app-password-ACL-test' | sha256sum)
                grep -Fq "user $prefix-app on #${digest%% *}" "$config"
                grep -Eq '^user default (reset|off)' "$config"
                grep -Fqx "masteruser $prefix-repl" "$config"
                grep -Fqx 'crash-log-enabled no' "$config"
                grep -Eq "^user $prefix-repl .*\+ping .*\+replconf .*\+psync" "$config"
                if grep -Fq 'synthetic-app-password-ACL-test' "$config"; then exit 1; fi
            fi
            expect_probe_status 0 127.0.0.1 "$redis_secret" ready "$redis_user"

            ROLE=sentinel
            setup_paths 3001
            config=$work/sentinel_3001.conf
            setup_render "$work" "${local_monitor[@]}" "${sentinel_mode[@]}"
            case $scenario in
                E)
                    grep -Eq '^user default .*nopass.*\(' "$config"
                    grep -Eq '^user sentinel-ops .*#[0-9a-f]{64}' "$config"
                    grep -Fq '&__sentinel__:hello)' "$config"
                    if grep -Eq '^sentinel sentinel-(user|pass)' "$config"; then exit 1; fi ;;
                F|G|I)
                    grep -Fqx "sentinel sentinel-user $prefix-sentinel-peer" "$config"
                    grep -Fq '&+sentinel' "$config"
                    if grep -Fq 'synthetic-sentinel-client-password-ACL-test' "$config"; then exit 1; fi ;;
            esac
            if [[ -n $redis_user ]]; then grep -Fqx "sentinel auth-user MyRedisHA $prefix-monitor" "$config"; fi
            expect_probe_status 0 127.0.0.1 "$sentinel_secret" ready "$sentinel_user"
        done
    done
    printf 'Isolated ACL rendering and readiness checks passed for scenarios A through I on v7 and v8.\n'
)

check_acl_renderer

# Exercise the real retained-instance lifecycle with an isolated filesystem and
# simulated host identity, binary validation and systemd boundaries.
check_retained_lifecycle() (
    local role=$1 port=$2 fixture=$work/lifecycle/${1}_$2
    local load=loaded active=active
    source <(sed -n '/^# Shared host lifecycle /,/^if \[\[ \${BASH_SOURCE/p' "$project/scripts/install-redis.sh" |
        sed '$d;s|/usr/local/bin/redis-cli|/bin/bash|g;s|/proc/self/mountinfo|"$fixture/mountinfo"|g')
    setup_init() { ROLE=$1; }
    setup_lock() { :; }
    setup_version() { VERSION=8.12.2; MAJOR=8; }
    setup_acl_host_diagnostics() { :; }
    setup_service_account() { [[ $1 == retained ]]; }
    setup_service_path() { setup_root_path "$@"; }
    setup_service_access() { :; }
    SERVICE_UID=$(id -u) SERVICE_GID=$(id -g)
    setpriv() { shift 6; "$@"; }
    setup_render() { setup_die 'Retained config was sent to the fresh renderer.'; }
    stat() {
        case $2 in
            '%a') printf '700\n' ;;
            '%u %a') printf '0 755\n' ;;
            *) command stat "$@" ;;
        esac
    }
    systemctl() {
        case $1 in
            show)
                printf 'LoadState=%s\nActiveState=%s\nResult=success\nMainPID=0\nControlPID=0\n' "$load" "$active"
                if [[ $load == loaded ]]; then printf 'FragmentPath=%s\nUnitFileState=disabled\n' "$UNIT"; fi ;;
            stop) active=inactive ;;
            daemon-reload)
                if [[ -f $UNIT ]]; then load=loaded; else load=not-found; fi ;;
            *) return 1 ;;
        esac
    }

    STATE_ROOT=$fixture/state LOG_ROOT=$fixture UNIT_ROOT=$fixture
    META_ROOT=$STATE_ROOT/.redis-setup
    ROLE=$role
    setup_paths "$port"
    mkdir -p -- "$INSTANCE" "$META"
    printf 'protected-mode yes\nrequirepass "synthetic-retained-test-password"\n' > "$fixture/expected.conf"
    if [[ $role == redis ]]; then
        printf 'replicaof Redis-Primary.internal 3001\n' >> "$fixture/expected.conf"
    else
        printf 'sentinel resolve-hostnames yes\nsentinel announce-hostnames yes\nsentinel monitor MyRedisHA Redis-Primary.internal 3001 2\n' >> "$fixture/expected.conf"
    fi
    printf '[Service]\nRestart=no\n' > "$fixture/expected.service"
    cp -- "$fixture/expected.conf" "$CONFIG"
    cp -- "$fixture/expected.service" "$META/unit.service"
    cp -- "$META/unit.service" "$UNIT"
    printf '8.12.2\n' > "$META/version"
    printf 'synthetic retained data\n' > "$INSTANCE/retained.db"
    printf 'synthetic retained log\n' > "$LOG"

    local output prefix
    for prefix in redis gb orders; do
        if [[ $role == redis ]]; then
            printf 'user %s-app on ~%s:synthetic:*\n' "$prefix" "$prefix" > "$CONFIG"
            printf 'user %s on\n' "$prefix-repl" "$prefix-monitor" redis-ops >> "$CONFIG"
            printf 'masteruser %s-repl\n' "$prefix" >> "$CONFIG"
        else
            printf 'user %s on\n' "$prefix-sentinel-client" "$prefix-sentinel-peer" sentinel-ops > "$CONFIG"
            printf 'sentinel sentinel-user %s-sentinel-peer\nsentinel auth-user MyRedisHA %s-monitor\n' "$prefix" "$prefix" >> "$CONFIG"
        fi
        cp "$CONFIG" "$fixture/before"
        setup_install "$role" "$port"
        setup_install "$role" "$port" --acl-prefix "$prefix"
        if (setup_install "$role" "$port" --acl-prefix other) 2>/dev/null; then exit 1; fi
        cmp "$CONFIG" "$fixture/before"
        if [[ $role == redis ]]; then
            sed 's/~[^ ]*/~other:synthetic:*/' "$fixture/before" > "$CONFIG"
            if (setup_install "$role" "$port" --acl-prefix "$prefix") 2>/dev/null; then exit 1; fi
            cp "$fixture/before" "$CONFIG"
        fi
        printf 'user another-app on\n' >> "$CONFIG"
        if (setup_install "$role" "$port" --acl-prefix "$prefix") 2>/dev/null; then exit 1; fi
        setup_install "$role" "$port"
    done
    rm -f -- "$fixture/before"
    cp "$fixture/expected.conf" "$CONFIG"
    if output=$( (setup_install "$role" "$port" --protected-mode=no) 2>&1); then
        printf 'A retained %s unexpectedly accepted fresh-only options.\n' "$role" >&2
        exit 1
    fi
    [[ $output == *"uninstall-$role.sh $port --purge"* ]]
    if (setup_install "$role" "$port" --bind ::) 2>/dev/null; then exit 1; fi
    if [[ $role == redis ]]; then
        if (setup_install redis "$port" 'replicaof another.internal 3001') 2>/dev/null; then exit 1; fi
    else
        if (setup_install sentinel "$port" MyRedisHA another.internal 3001) 2>/dev/null; then exit 1; fi
    fi
    cmp "$CONFIG" "$fixture/expected.conf"
    if [[ $role == redis ]]; then
        for limit in 0 16gb 6gb; do
            printf 'maxmemory %s\n' "$limit" > "$CONFIG"
            cat "$fixture/expected.conf" >> "$CONFIG"
            cp "$CONFIG" "$fixture/before"
            setup_install redis "$port"
            if output=$( (setup_install redis "$port" --maxmemory 4gb) 2>&1); then exit 1; fi
            [[ $output == *'conflicts with the retained configuration'* ]]
            if [[ $limit != 0 ]]; then
                setup_install redis "$port" --maxmemory "$(setup_memory_bytes "$limit")"
            fi
            cmp "$CONFIG" "$fixture/before"
        done
        mv "$fixture/before" "$fixture/expected.conf"
        for directive in include '"include"' "'include'"; do
            cp "$fixture/expected.conf" "$CONFIG"
            printf '%s /run/extra.conf\n' "$directive" >> "$CONFIG"
            setup_install redis "$port"
            if output=$( (setup_install redis "$port" --maxmemory 6gb) 2>&1); then exit 1; fi
            [[ $output == *'Cannot verify a single retained'* ]]
        done
        cp "$fixture/expected.conf" "$CONFIG"
    fi
    setup_install "$role" "$port"
    setup_uninstall "$role" "$port"
    [[ ! -e $UNIT ]]
    if [[ $role == redis ]]; then
        mv "$INSTANCE" "$META/pending-instance"
        if output=$( (setup_install redis "$port" --maxmemory 4gb) 2>&1); then exit 1; fi
        [[ $output == *'conflicts with the retained configuration'* && ! -e $INSTANCE ]]
        cmp "$fixture/expected.conf" "$META/pending-instance/$NAME.conf"
        setup_install redis "$port" --maxmemory 6144mb
    fi
    setup_install "$role" "$port"
    [[ $active == inactive ]]
    cmp -- "$fixture/expected.conf" "$CONFIG"
    cmp -- "$fixture/expected.service" "$UNIT"
    grep -Fxq 'synthetic retained data' "$INSTANCE/retained.db"
    grep -Fxq 'synthetic retained log' "$LOG"
    setup_lifecycle_cleanup
    trap - EXIT

    # Reconcile a managed legacy probe, then replay interrupted metadata publication.
    printf 'bind 127.0.0.1\n' >> "$CONFIG"
    printf 'ExecStartPost=/bin/true\n' >> "$UNIT"
    cp -- "$UNIT" "$META/unit.service"
    setup_reconcile_readiness "$role" "$port"
    grep -q '^LimitCORE=0$' "$UNIT"
    grep -q '^ExecStartPost=/bin/sh ' "$UNIT"
    grep -Fq ' readiness 127.0.0.1 ' "$UNIT"
    cp -- "$UNIT" "$META/readiness-unit.pending"
    cp -- "$fixture/expected.service" "$META/unit.service"
    setup_reconcile_readiness "$role" "$port"
    [[ ! -e $META/readiness-unit.pending ]]
    cmp -- "$META/unit.service" "$UNIT"
    setup_reconcile_readiness "$role" "$port"
    [[ $(grep -c '^LimitCORE=0$' "$UNIT") == 1 ]]
    cmp -- "$META/unit.service" "$UNIT"
    for bind in 0.0.0.0 :: 192.0.2.11 2001:DB8::11; do
        sed -i "s/^bind .*/bind $bind/" "$CONFIG"
        setup_reconcile_readiness "$role" "$port"
        case $bind in 0.0.0.0) probe=127.0.0.1 ;; ::) probe=::1 ;; *) probe=$bind ;; esac
        grep -Fq " readiness $probe " "$UNIT"
        cmp -- "$META/unit.service" "$UNIT"
    done
    sed -i 's/^bind .*/bind redis-primary.internal/' "$CONFIG"
    if (setup_reconcile_readiness "$role" "$port") 2>/dev/null; then exit 1; fi
    printf 'PASS %s managed readiness reconciliation and interrupted replay\n' "$role"

    # Switch back to the real fresh renderer. Only the host boundaries are
    # simulated. Start with an incorrect upstream, then correct it via purge.
    source "$project/scripts/gen-redis-settings.sh"
    setup_init() { ROLE=$1; }
    setup_lock() { :; }
    setup_listener_port() { :; }
    setup_version() { VERSION=8.12.2; MAJOR=8; }
    setup_service_account() { :; }
    LOCK=$fixture/lock
    cp /proc/self/mountinfo "$fixture/mountinfo"
    local fault='' registration=disabled result=success pid=0 sibling=$STATE_ROOT/${role}_3999
    local -a old corrected
    if [[ $role == redis ]]; then
        old=('replicaof 10.0.0.99 3002' --persistence=rdb)
        corrected=('replicaof 10.0.0.11 3002' --persistence=rdb)
    else
        old=(MyRedisHA 10.0.0.99 3001 --bind 0.0.0.0)
        corrected=(MyRedisHA 10.0.0.11 3001 --bind 0.0.0.0)
    fi
    ss() { if [[ $fault == listener ]]; then echo busy; fi; }
    systemctl() {
        case $1 in
            show)
                printf 'LoadState=%s\nActiveState=%s\nResult=%s\nMainPID=%s\nControlPID=0\n' "$load" "$active" "$result" "$pid"
                if [[ $fault == ambiguous ]]; then return 1; fi
                printf 'ControlGroup=\nDropInPaths=\n'
                if [[ $load == loaded ]]; then printf 'FragmentPath=%s\nUnitFileState=%s\n' "$UNIT" "$registration"
                else printf 'FragmentPath=\nUnitFileState=\n'; fi ;;
            stop)
                [[ $fault != stop ]] || return 1
                active=inactive
                if [[ $fault == survivor ]]; then pid=77; fi
                if [[ $fault == timeout ]]; then result=timeout active=failed; fi ;;
            disable) registration=disabled ;;
            reset-failed) active=inactive result=success ;;
            daemon-reload)
                [[ $fault != reload ]] || return 1
                if [[ -f $UNIT ]]; then load=loaded; else load=not-found; fi ;;
            start) active=active ;;
            is-active) [[ $active == active ]] ;;
            *) return 1 ;;
        esac
    }
    rm() {
        if [[ $fault == interrupt && ${!#} == "$LOG" ]] ||
           [[ $fault == finalize && ${!#} == "$META_ROOT/.purge-$NAME.done" ]]; then exit 79; fi
        command rm "$@"
    }
    reject_purge() {
        if output=$( (setup_uninstall "$role" "$port" --purge) 2>&1); then
            printf 'Unexpected purge success: %s\n' "$fault" >&2; exit 1
        fi
        [[ $output == *"$1"* ]] || { printf 'Expected %s, got %s\n' "$1" "$output" >&2; exit 1; }
    }
    fresh_fixture() {
        setup_install "$role" "$port" "$@"
        setup_lifecycle_cleanup
        trap - EXIT
        [[ $active == active && -f $UNIT ]]
    }
    rm -- "$INSTANCE/retained.db" "$CONFIG" "$UNIT" "$LOG" "$META/version" "$META/unit.service"
    rmdir -- "$INSTANCE" "$META"
    load=not-found
    fresh_fixture "${old[@]}"
    cp "$CONFIG" "$fixture/expected.conf"
    cp "$UNIT" "$fixture/expected.service"
    if [[ $role == redis ]]; then printf 'REDIS0011synthetic' > "$INSTANCE/dump_$port.rdb"; fi
    mkdir "$sibling"
    printf 'untouched\n' > "$sibling/control"
    cp "$sibling/control" "$LOG.1"
    setup_uninstall "$role" "$port"
    if output=$( (setup_install "$role" "$port" "${corrected[@]}") 2>&1); then exit 1; fi
    [[ $output == *"Restore: sudo sh ./scripts/install-$role.sh $port"* &&
       $output == *"uninstall-$role.sh $port --purge"* && $output != *maxmemory* ]]
    setup_install "$role" "$port"
    [[ $active == inactive ]]
    cmp "$CONFIG" "$fixture/expected.conf"
    setup_lifecycle_cleanup
    trap - EXIT
    if [[ $role == redis ]]; then grep -q synthetic "$INSTANCE/dump_$port.rdb"; fi

    for args in '' '0 --purge' '01 --purge' '65536 --purge' "--purge $port" "$port --force" "$port --purge --purge"; do
        read -ra argv <<< "$args"
        if (setup_uninstall "$role" "${argv[@]}") 2>/dev/null; then exit 1; fi
    done
    ln -s "$sibling/control" "$INSTANCE/unexpected"
    reject_purge 'Unexpected contents'
    rm "$INSTANCE/unexpected"
    mv "$CONFIG" "$fixture/original"
    ln -s "$fixture/original" "$CONFIG"
    reject_purge 'Unsafe instance file'
    rm "$CONFIG"
    mv "$fixture/original" "$CONFIG"
    ln "$CONFIG" "$fixture/alias"
    reject_purge 'hard link'
    rm "$fixture/alias"
    if [[ $role == redis ]]; then
        printf 'not an RDB' > "$INSTANCE/dump_$port.rdb"
        reject_purge 'Unrecognized Redis snapshot'
        printf 'REDIS0011synthetic' > "$INSTANCE/dump_$port.rdb"
    fi
    sed -i "s/$NAME/${role}_3999/g" "$META/unit.service"
    reject_purge 'Saved service'
    cp "$UNIT" "$META/unit.service"
    printf '9.0.0\n' > "$META/version"
    reject_purge 'release'
    printf '8.12.2\n' > "$META/version"
    printf 'port 3999\n' >> "$CONFIG"
    reject_purge 'configuration identity'
    cp "$fixture/expected.conf" "$CONFIG"
    printf '1 2 0:1 / %s rw - tmpfs tmpfs rw\n' "$CONFIG" > "$fixture/mountinfo"
    reject_purge 'mount boundaries'
    cp /proc/self/mountinfo "$fixture/mountinfo"
    active=active registration=enabled
    for fault in stop survivor timeout ambiguous; do
        case $fault in
            stop) reject_purge 'Could not stop' ;;
            survivor) reject_purge 'active state or processes' ;;
            timeout) reject_purge 'stop cleanly' ;;
            ambiguous) reject_purge 'systemd process state' ;;
        esac
        cmp "$UNIT" "$fixture/expected.service"
        cmp "$CONFIG" "$fixture/expected.conf"
    done
    active=failed fault=timeout
    reject_purge 'stop cleanly'
    active=active fault=reload
    reject_purge 'reload failed'
    [[ ! -e $UNIT && -f $CONFIG && -f $LOG ]]
    load=not-found active=inactive registration=disabled
    fault=listener
    reject_purge 'still in use'
    fault=''
    exec 8< "$CONFIG"
    reject_purge 'still open'
    exec 8<&-
    fault=interrupt
    reject_purge 'incomplete'
    [[ -f $META_ROOT/.purge-$NAME && ! -e $INSTANCE && -f $LOG ]]
    if (setup_install "$role" "$port") 2>/dev/null; then exit 1; fi
    fault=''
    mv "$META" "$META.moved"
    reject_purge 'metadata changed'
    mv "$META.moved" "$META"
    mv "$META/purge-data" "$fixture/moved"
    reject_purge 'staged instance'
    mv "$fixture/moved" "$META/purge-data"
    printf 'replacement\n' > "$META/purge-data/$NAME.conf"
    reject_purge 'File changed'
    grep -Fxq replacement "$META/purge-data/$NAME.conf"
    rm "$META/purge-data/$NAME.conf"
    mkdir "$INSTANCE"
    reject_purge 'Instance changed'
    rmdir "$INSTANCE"
    setup_uninstall "$role" "$port" --purge
    [[ ! -e $INSTANCE && ! -e $META && ! -e $LOG && ! -e $UNIT ]]
    fresh_fixture "${corrected[@]}"
    if [[ $role == redis ]]; then
        grep -Fxq 'replicaof 10.0.0.11 3002' "$CONFIG"
        [[ ! -e $INSTANCE/dump_$port.rdb ]]
    else
        grep -Fxq 'sentinel monitor MyRedisHA 10.0.0.11 3001 2' "$CONFIG"
    fi
    registration=enabled
    setup_uninstall "$role" "$port" --purge
    [[ $registration == disabled && ! -e $UNIT && ! -e $META && ! -e $LOG ]]
    fresh_fixture "${old[@]}"
    setup_uninstall "$role" "$port"
    fault=finalize
    reject_purge 'incomplete'
    [[ ! -e $META && -f $META_ROOT/.purge-$NAME.done ]]
    if (setup_install "$role" "$port" "${old[@]}") 2>/dev/null; then exit 1; fi
    fault=''
    setup_uninstall "$role" "$port" --purge
    local major
    setup_version() { MAJOR=$major VERSION=$major.0.0; }
    for major in 5 6 7; do
        if [[ $role == redis && $major != 7 ]]; then fresh_fixture "${corrected[0]}"
        else fresh_fixture "${corrected[@]}"; fi
        setup_uninstall "$role" "$port"
        setup_uninstall "$role" "$port" --purge
        [[ ! -e $META && ! -e $INSTANCE && ! -e $LOG ]]
    done
    cmp "$sibling/control" "$LOG.1"
    grep -Fxq untouched "$LOG.1"
    rm "$sibling/control" "$LOG.1" "$fixture/mountinfo"
    rmdir "$sibling"
    printf 'PASS %s registered and retained purge, interruption, refusal and corrected fresh install\n' "$role"
)

check_retained_lifecycle redis 3001
check_retained_lifecycle sentinel 30001
printf 'Isolated existing-instance retry, uninstall and stopped restore checks passed for both roles.\n'
