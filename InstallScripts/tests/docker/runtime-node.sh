#!/bin/bash
set -euo pipefail
set +x
umask 077

tree=/opt/InstallScripts
credentials=/run/redis-docker-test
credential_kinds=(redis sentinel wrong app repl monitor redis-ops sentinel-client sentinel-peer sentinel-ops)

account() {
    case $1 in redis) printf redis ;; sentinel) printf redis-sentinel ;; esac
}

identity() {
    service=$(account "$role")
    name=${role}_${port}
    directory=/opt/redis/$name
    config=$directory/$name.conf
    pidfile=/run/$name/$role.pid
    log=/var/log/redis/$name.log
}

initialize() {
    local user
    for user in redis redis-sentinel; do
        id "$user" >/dev/null 2>&1 || useradd --system --user-group --no-create-home \
            --home-dir /nonexistent --shell /usr/sbin/nologin "$user"
    done
    install -d -m 0755 /opt/redis /var/log/redis
    install -d -m 0700 "$credentials"
}

render() {
    local expected=$1 output status=0
    shift
    output=$("$tree/scripts/gen-$role-settings.sh" "$port" "$@" 2>&1) || status=$?
    if [[ $expected == success && $status == 0 ]]; then
        return 0
    fi
    if [[ $expected != success && $status != 0 && $output == *"$expected"* ]]; then
        printf 'PASS %s generator rejection, exit %s\n' "$role" "$status"
        return 0
    fi
    printf 'FAIL %s generator expected %s, exit %s\n' "$role" "$expected" "$status" >&2
    return 1
}

prepare() {
    render success "$@"
    install -d -o "$service" -g "$service" -m 0700 "$directory"
    install -m 0600 -o "$service" -g "$service" "$tree/generated/$name/$name.conf" "$config"
    if [[ ! -e $log ]]; then
        install -m 0600 -o "$service" -g "$service" /dev/null "$log"
    fi
}

start() {
    local executable=redis-server
    [[ $role == redis ]] || executable=redis-sentinel
    install -d -o "$service" -g "$service" -m 0750 "${pidfile%/*}"
    cd "$directory"
    # Startup may print a config line before opening its log. Keep its output local.
    if ! runuser -u "$service" -- "/usr/local/bin/$executable" "$config" "$@" >/dev/null 2>&1; then
        printf 'FAIL %s process launch\n' "$name" >&2
        return 1
    fi
}

stop() {
    local signal=$1 pid
    [[ -r $pidfile ]] || return 0
    read -r pid < "$pidfile"
    [[ $pid =~ ^[0-9]+$ && $pid -gt 1 ]]
    [[ $(ps -o euid= -p "$pid" | tr -d ' ') == "$(id -u "$service")" ]]
    kill "-$signal" "$pid"
    for ((attempt=0; attempt<100; attempt++)); do
        if ! kill -0 "$pid" 2>/dev/null || [[ $(ps -o stat= -p "$pid") == Z* ]]; then
            rm -f -- "$pidfile"
            return 0
        fi
        sleep 0.1
    done
    return 1
}

verify() {
    local bind=$1 pid
    read -r pid < "$pidfile"
    [[ $(ps -o euid= -p "$pid" | tr -d ' ') == "$(id -u "$service")" ]]
    [[ $(stat -c '%U:%G:%a' "$config") == "$service:$service:600" ]]
    [[ $(stat -c '%U:%G:%a' "$directory") == "$service:$service:700" ]]
    [[ $(stat -c '%U:%G:%a' "$log") == "$service:$service:600" ]]
    runuser -u "$service" -- ss -Hltnp "sport = :$port" |
        grep -F "pid=$pid," | grep -Fq "$bind:$port "
    printf 'PASS %s process identity, listener %s:%s and state permissions\n' "$name" "$bind" "$port"
}

case $1 in
    initialize) initialize; exit ;;
    generate-credentials)
        python3 -c 'import secrets, sys; print(*(secrets.token_hex(20) for _ in sys.argv[1:]), sep="\n")' "${credential_kinds[@]}" |
            bash "$0" read-credentials
        exit ;;
    read-credentials)
        for kind in "${credential_kinds[@]}"; do
            IFS= read -r value
            [[ $value =~ ^[0-9a-f]{40}$ ]]
            printf '%s\n' "$value" > "$credentials/$kind.pass"
        done
        exit ;;
    write-credentials)
        for kind in "${credential_kinds[@]}"; do cat -- "$credentials/$kind.pass"; done
        exit ;;
    probe)
        shift
        case $3 in
            -) ;;
            redis|sentinel|wrong) set -- "$1" "$2" "$credentials/$3.pass" "${@:4}" ;;
            redis-app|redis-repl|redis-monitor|redis-sentinel-client|redis-sentinel-peer)
                set -- "$1" "$2" "$3:$credentials/${3#redis-}.pass" "${@:4}" ;;
            redis-ops|sentinel-ops) set -- "$1" "$2" "$3:$credentials/$3.pass" "${@:4}" ;;
            wrong-app) set -- "$1" "$2" "redis-app:$credentials/wrong.pass" "${@:4}" ;;
            repl-as-app) set -- "$1" "$2" "redis-app:$credentials/repl.pass" "${@:4}" ;;
            peer-as-client) set -- "$1" "$2" "redis-sentinel-client:$credentials/sentinel-peer.pass" "${@:4}" ;;
            *) exit 2 ;;
        esac
        exec python3 "$tree/tests/docker/runtime-resp.py" "$@" ;;
    insecure-file)
        install -m 0644 "$credentials/redis.pass" "$credentials/insecure.pass"
        exit ;;
    rotate-logs)
        logrotate -f -s "$credentials/logrotate.state" "$tree/templates/logrotate/logrotate.conf"
        exit ;;
esac

operation=$1 role=$2 port=$3
shift 3
[[ $role == redis || $role == sentinel ]]
[[ $port =~ ^[0-9]+$ ]]
identity
case $operation in
    prepare) prepare "$@" ;;
    reject) render "$@" ;;
    start) start ;;
    start-slow-load) start --key-load-delay 150000 --loading-process-events-interval-bytes 1024 ;;
    stop) stop "$@" ;;
    verify) verify "$@" ;;
    replace-upstream)
        # While fenced, change only the old primary's upstream before startup.
        sed -i -E '/^(slaveof|replicaof)[[:blank:]]/d' "$config"
        printf '\nreplicaof %s %s\n' "$1" "$2" >> "$config" ;;
    check-upstream)
        awk -v host="$1" -v port="$2" '
            $1 == "slaveof" || $1 == "replicaof" { correct = ($2 == host && $3 == port) }
            END { exit !correct }
        ' "$config" ;;
    check-primary)
        awk '$1 == "slaveof" || $1 == "replicaof" { found = 1 }
             END { exit found }' "$config" ;;
    sentinel-id)
        awk '$1 == "sentinel" && $2 == "myid" && $3 ~ /^[0-9a-f]+$/ {print $3}' "$config" ;;
    check-monitor)
        grep -Fqx "sentinel monitor $1 $2 $3 2" "$config" ;;
    failure-detected-ms)
        [[ $4 =~ ^[0-9]+$ ]]
        while IFS= read -r event_time; do
            event_ms=$(date -u -d "$event_time" +%s%3N 2>/dev/null) || continue
            if (( event_ms >= $4 )); then
                printf '%s\n' "$((event_ms - $4))"
                exit 0
            fi
        done < <(awk -v group="$1" -v host="$2" -v port="$3" '
            $7 == "+sdown" && $8 == "master" && $9 == group && $10 == host && $11 == port &&
            $2 ~ /^[0-9][0-9]?$/ && $3 ~ /^(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)$/ &&
            $4 ~ /^[0-9][0-9][0-9][0-9]$/ &&
            $5 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]$/ {
                print $2, $3, $4, $5
            }' "$log")
        exit 1 ;;
    snapshot-move)
        mv -- "$directory/dump_$port.rdb" "$directory/held.rdb" ;;
    snapshot-restore)
        mv -- "$directory/held.rdb" "$directory/dump_$port.rdb" ;;
    snapshot-verify)
        [[ $(stat -c '%U:%G:%a' "$directory/dump_$port.rdb") == "$service:$service:600" ]] ;;
    rotation-verify)
        [[ -s $log.1 && -s $log && $(stat -c '%U:%G:%a' "$log") == "$service:$service:640" ]] ;;
    reset)
        stop TERM
        rm -f -- "$config" "$log" "$log.1" "$directory/dump_$port.rdb"
        rmdir -- "$directory" 2>/dev/null || :
        rm -f -- "$tree/generated/$name/$name.conf" "$tree/generated/$name/$name.service"
        rmdir -- "$tree/generated/$name" 2>/dev/null || : ;;
    *) exit 2 ;;
esac
