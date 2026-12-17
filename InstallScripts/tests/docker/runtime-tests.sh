# Sourced by run-tests.sh after the published binaries reach the runtime services.
runtime_source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
runtime_script=/opt/InstallScripts/tests/docker/runtime-node.sh
runtime_credentials=/run/redis-docker-test
runtime_group=MyRedisHA

runtime_node() {
    local node=$1
    shift
    compose exec -T "$node" bash "$runtime_script" "$@"
}

runtime_initialize() {
    local node=$1
    tar -C "$runtime_source_dir" -cf - runtime-node.sh runtime-resp.py |
        compose exec -T "$node" bash -c '
            set -eu
            cd /opt/InstallScripts/tests/docker
            tar --no-same-owner -xf -
            sed -i "s/\r$//" runtime-node.sh runtime-resp.py
            chmod 0755 runtime-node.sh
            chmod 0644 runtime-resp.py
        '
    runtime_node "$node" initialize
}

runtime_address() {
    local container
    container=$(compose ps -q "$1") || return
    [[ -n $container ]] || return 1
    engine inspect --format "{{(index .NetworkSettings.Networks \"${TEST_PROJECT}_runtime\").IPAddress}}" "$container" |
        tr -d '\r'
}

runtime_query() {
    local from=$1
    shift
    runtime_node "$from" probe "$@"
}

runtime_expect() {
    local expected=$1 label=$2 received
    shift 2
    if received=$("$@") && [[ $received == "$expected" ]]; then
        printf 'PASS %s\n' "$label"
        return 0
    fi
    printf 'FAIL %s\n' "$label" >&2
    return 1
}

runtime_wait() {
    local duration=$1 label=$2 deadline
    shift 2
    deadline=$((SECONDS + duration))
    until "$@"; do
        if (( SECONDS >= deadline )); then
            printf 'FAIL %s (timeout %ss)\n' "$label" "$duration" >&2
            return 1
        fi
        sleep 0.3
    done
}

runtime_is() {
    local expected=$1 actual
    shift
    actual=$("$@") && [[ $actual == "$expected" ]]
}

runtime_start() {
    local node=$1 role=$2 port=$3 host=$4 auth=$5 bind=$6
    runtime_node "$node" start "$role" "$port"
    runtime_wait 20 "$node $role $port protocol ready" runtime_is PONG \
        runtime_query "$node" "$host" "$port" "$auth" PING
    runtime_node "$node" verify "$role" "$port" "$bind"
}

runtime_config() {
    local host=$1 port=$2 parameter=$3 expected=$4
    runtime_expect "$parameter${expected:+$'\n'$expected}" "Redis $port effective $parameter" \
        runtime_query node1 "$host" "$port" - CONFIG GET "$parameter"
}

runtime_single() {
    local version=$1 major=${1%%.*} address password sentinel_password bind host remote
    local -a cache=() redis_auth=() sentinel_auth=()
    address=$(runtime_address node1)
    [[ -n $address ]]

    runtime_initialize node1
    runtime_initialize client
    runtime_node node1 generate-credentials
    runtime_node node1 write-credentials | runtime_node client read-credentials
    runtime_node node1 insecure-file

    if (( major >= 7 )); then
        cache=(--persistence=cache)
        runtime_node node1 reject redis 3099 "requires --persistence"
        runtime_node node1 reject redis 3099 'Expected PORT' --persistence=invalid
    fi
    runtime_node node1 reject redis 3099 'Expected --protected-mode' "${cache[@]}" --protected-mode=invalid
    runtime_node node1 reject sentinel 30999 'Expected --protected-mode' "$runtime_group" 127.0.0.1 3001 --protected-mode=invalid
    runtime_node node1 reject redis 3099 'must be readable and private to root' "${cache[@]}" \
        --password-file "$runtime_credentials/insecure.pass"
    runtime_node node1 reject redis 3099 'root-owned regular file' "${cache[@]}" \
        --password-file "$runtime_credentials/missing.pass"
    if [[ $version == 5.0.0 ]]; then
        for password in redis sentinel; do
            runtime_node node1 reject sentinel 30999 '5.0.1' "$runtime_group" 127.0.0.1 3001 \
                "--$password-password-file" "$runtime_credentials/$password.pass"
        done
    else
        for password in redis sentinel; do
            runtime_node node1 reject sentinel 30999 'must be readable and private to root' "$runtime_group" 127.0.0.1 3001 \
                "--$password-password-file" "$runtime_credentials/insecure.pass"
            runtime_node node1 reject sentinel 30999 'root-owned regular file' "$runtime_group" 127.0.0.1 3001 \
                "--$password-password-file" "$runtime_credentials/missing.pass"
        done
    fi

    for password in - redis; do
        for sentinel_password in - sentinel; do
            if [[ $version == 5.0.0 && $password$sentinel_password != -- ]]; then
                continue
            fi
            redis_auth=()
            sentinel_auth=()
            if [[ $password == redis ]]; then
                redis_auth=(--password-file "$runtime_credentials/redis.pass")
                sentinel_auth=(--redis-password-file "$runtime_credentials/redis.pass")
            fi
            if [[ $sentinel_password == sentinel ]]; then
                sentinel_auth+=(--sentinel-password-file "$runtime_credentials/sentinel.pass")
            fi
            runtime_node node1 prepare redis 3001 "${cache[@]}" "${redis_auth[@]}"
            runtime_node node1 prepare sentinel 30001 "$runtime_group" "$address" 3001 "${sentinel_auth[@]}"
            runtime_start node1 redis 3001 127.0.0.1 "$password" 0.0.0.0
            runtime_start node1 sentinel 30001 127.0.0.1 "$sentinel_password" 0.0.0.0
            runtime_auth client "$address" 3001 "$password"
            runtime_auth client "$address" 30001 "$sentinel_password"
            runtime_wait 12 "Sentinel monitors Redis with selected upstream authentication" \
                runtime_master_visible "$address" "$sentinel_password"
            printf 'PASS %s authentication combination Redis=%s Sentinel=%s\n' "$version" "$password" "$sentinel_password"
            runtime_node node1 reset sentinel 30001
            runtime_node node1 reset redis 3001
        done
    done
    if [[ $version == 5.0.0 ]]; then
        runtime_node node1 prepare redis 3001 --password-file "$runtime_credentials/redis.pass"
        runtime_start node1 redis 3001 127.0.0.1 redis 0.0.0.0
        runtime_auth client "$address" 3001 redis
        runtime_node node1 reset redis 3001
    fi

    for bind in 127.0.0.1 "$address" 0.0.0.0; do
        local -a bind_options=(--bind "$bind" --protected-mode=yes)
        host=$bind
        [[ $bind != 0.0.0.0 ]] || host=127.0.0.1
        remote=PONG
        if [[ $bind == 127.0.0.1 ]]; then
            remote=REFUSED
        elif (( major >= 7 )); then
            remote=DENIED
        fi
        runtime_node node1 prepare redis 3001 "${cache[@]}" "${bind_options[@]}"
        runtime_node node1 prepare sentinel 30001 "$runtime_group" 127.0.0.1 3001 "${bind_options[@]}"
        if [[ $bind == "$address" && $remote == DENIED ]]; then
            # The private address is also non-loopback when dialed within this container.
            runtime_node node1 start redis 3001
            runtime_node node1 start sentinel 30001
            runtime_wait 20 "private Redis protected-mode response" runtime_is DENIED \
                runtime_query node1 "$host" 3001 - PING
            runtime_wait 20 "private Sentinel protected-mode response" runtime_is DENIED \
                runtime_query node1 "$host" 30001 - PING
            runtime_node node1 verify redis 3001 "$bind"
            runtime_node node1 verify sentinel 30001 "$bind"
        else
            runtime_start node1 redis 3001 "$host" - "$bind"
            runtime_start node1 sentinel 30001 "$host" - "$bind"
        fi
        runtime_expect "$remote" "$version Redis protected=yes bind=$bind remote=$remote" runtime_query client "$address" 3001 - PING
        runtime_expect "$remote" "$version Sentinel protected=yes bind=$bind remote=$remote" runtime_query client "$address" 30001 - PING
        runtime_node node1 reset sentinel 30001
        runtime_node node1 reset redis 3001
    done
    runtime_node node1 prepare redis 3001 "${cache[@]}" --bind "$address" --protected-mode=no
    runtime_node node1 prepare sentinel 30001 "$runtime_group" "$address" 3001 --bind "$address" --protected-mode=no
    runtime_start node1 redis 3001 "$address" - "$address"
    runtime_start node1 sentinel 30001 "$address" - "$address"
    runtime_expect PONG 'Redis explicit private bind remote connectivity' runtime_query client "$address" 3001 - PING
    runtime_expect PONG 'Sentinel explicit private bind remote connectivity' runtime_query client "$address" 30001 - PING
    runtime_node node1 rotate-logs
    runtime_expect OK 'Redis command writes log after rotation' runtime_query node1 "$address" 3001 - SAVE
    runtime_expect OK 'Sentinel command writes log after rotation' runtime_query node1 "$address" 30001 - \
        SENTINEL SET "$runtime_group" down-after-milliseconds 4000
    runtime_wait 5 'Redis log continuity' runtime_node node1 rotation-verify redis 3001
    runtime_wait 5 'Sentinel log continuity' runtime_node node1 rotation-verify sentinel 30001
    printf 'PASS production logrotate rule and continued Redis/Sentinel log writes\n'
    runtime_node node1 reset sentinel 30001
    runtime_node node1 reset redis 3001

    runtime_hostnames "$version"
    runtime_persistence "$version"
    if [[ $version == 8.12.2 ]]; then runtime_loading "$address"; fi
}

# Use two Redis ports on the same test node. Its Compose name is resolvable
# before the primary starts, and a forced failover does not require an election.
runtime_hostnames() {
    local version=$1 major=${1%%.*} minor=${1#*.} named=no
    local -a cache=() query=(runtime_query node1 127.0.0.1)
    local -a sentinel=("${query[@]}" 30001 - SENTINEL)
    if (( major >= 7 )); then cache=(--persistence=cache); fi
    if (( major >= 7 || (major == 6 && ${minor%%.*} >= 2) )); then named=yes; fi

    runtime_node node1 prepare redis 3002 'slaveof node1 3001' "${cache[@]}"
    runtime_start node1 redis 3002 127.0.0.1 - 0.0.0.0
    if [[ $named == yes ]]; then
        # Explicit fixture identity so the promoted replica also has a known name.
        runtime_expect OK 'replica announces its name' "${query[@]}" 3002 - CONFIG SET replica-announce-ip node1
    fi
    runtime_node node1 prepare redis 3001 "${cache[@]}"
    runtime_start node1 redis 3001 127.0.0.1 - 0.0.0.0
    runtime_expect OK 'seed hostname replication' "${query[@]}" 3001 - SET test:address online
    runtime_wait 40 'replication by name' runtime_is online "${query[@]}" 3002 - GET test:address
    runtime_expect OK 'rewrite hostname upstream' "${query[@]}" 3002 - CONFIG REWRITE
    runtime_node node1 check-upstream redis 3002 node1 3001
    runtime_node node1 stop redis 3002 TERM
    runtime_start node1 redis 3002 127.0.0.1 - 0.0.0.0
    runtime_expect OK 'write after replica restart' "${query[@]}" 3001 - SET test:address restarted
    runtime_wait 40 'replication after restart' runtime_is restarted "${query[@]}" 3002 - GET test:address

    if [[ $named == no ]]; then
        runtime_node node1 reject sentinel 30001 'requires Redis 6.2' "$runtime_group" node1 3001
    else
        runtime_node node1 prepare sentinel 30001 "$runtime_group" node1 3001
        runtime_start node1 sentinel 30001 127.0.0.1 - 0.0.0.0
        runtime_node node1 check-monitor sentinel 30001 "$runtime_group" node1 3001
        runtime_expect OK 'flush hostname monitor' "${sentinel[@]}" FLUSHCONFIG
        runtime_node node1 stop sentinel 30001 TERM
        runtime_start node1 sentinel 30001 127.0.0.1 - 0.0.0.0
        runtime_expect $'node1\n3001' 'hostname after restart' "${sentinel[@]}" GET-MASTER-ADDR-BY-NAME "$runtime_group"
        runtime_wait 35 'force promotion of named replica' runtime_is OK "${sentinel[@]}" FAILOVER "$runtime_group"
        runtime_wait 40 'hostname after promotion' runtime_is $'node1\n3002' "${sentinel[@]}" GET-MASTER-ADDR-BY-NAME "$runtime_group"
        runtime_wait 40 'old primary follows new hostname' runtime_node node1 check-upstream redis 3001 node1 3002
        runtime_expect OK 'write to promoted replica' "${query[@]}" 3002 - SET test:address promoted
        runtime_wait 40 'replication after failover' runtime_is promoted "${query[@]}" 3001 - GET test:address
        runtime_expect OK 'flush promoted hostname' "${sentinel[@]}" FLUSHCONFIG
        runtime_node node1 check-monitor sentinel 30001 "$runtime_group" node1 3002
        runtime_node node1 reset sentinel 30001
    fi
    runtime_node node1 reset redis 3001
    runtime_node node1 reset redis 3002
    printf 'PASS Redis %s hostname replication and Sentinel version behaviour\n' "$version"
}

runtime_master_visible() {
    local address=$1 auth=$2 status
    status=$(runtime_query client "$address" 30001 "$auth" SENTINEL MASTER "$runtime_group") || return
    [[ $status == *$'\nflags\nmaster\n'* && $status == *$'\nlast-ok-ping-reply\n'* ]] || return 1
    # A brand-new monitor can initially report "master" before its first AUTH.
    [[ $(runtime_query client "$address" 30001 "$auth" SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group") == "$address"$'\n3001' ]] || return 1
    [[ $status =~ last-ok-ping-reply$'\n'([0-9]+) ]] && (( BASH_REMATCH[1] < 2500 )) || return 1
    [[ $status =~ info-refresh$'\n'([0-9]+) ]] && (( BASH_REMATCH[1] > 0 && BASH_REMATCH[1] < 12000 ))
}

runtime_auth() {
    local client=$1 address=$2 port=$3 mode=$4
    runtime_expect PONG "port $port correct authentication mode $mode" runtime_query "$client" "$address" "$port" "$mode" PING
    if [[ $mode != - ]]; then
        runtime_expect NOAUTH "port $port rejects missing credentials" runtime_query "$client" "$address" "$port" - PING
        runtime_expect WRONGPASS "port $port rejects incorrect credentials" runtime_query "$client" "$address" "$port" wrong PING
    fi
}

runtime_persistence() {
    local version=$1 major=${1%%.*} mode expected legacy_save='3600 1 300 100 60 10000'
    local host=127.0.0.1 port=3001 memory=17179869184
    local -a modes=(legacy) selection=()
    # These branches clear compiled-in save rules before reading a config file.
    case $version in
        5.*|6.0.*) legacy_save='' ;;
    esac
    if (( major >= 7 )); then modes=(cache rdb); fi
    for mode in "${modes[@]}"; do
        case $mode in
            legacy) expected=$legacy_save ;;
            cache)
                selection=(--persistence=cache)
                expected=''
                memory=$(compose exec -T node1 python3 -c 'print(int(open("/proc/meminfo").readline().split()[1])*1024*70//100)') ;;
            rdb) selection=(--persistence=rdb --maxmemory 4gb); expected='3600 1 300 100 60 10000'; memory=4294967296 ;;
        esac
        runtime_node node1 prepare redis "$port" "${selection[@]}"
        runtime_start node1 redis "$port" "$host" - 0.0.0.0
        runtime_config "$host" "$port" bind 0.0.0.0
        runtime_config "$host" "$port" protected-mode no
        runtime_config "$host" "$port" save "$expected"
        runtime_config "$host" "$port" appendonly no
        runtime_config "$host" "$port" maxmemory "$memory"
        if (( major >= 7 )); then
            runtime_config "$host" "$port" maxmemory-policy volatile-ttl
            runtime_expect OK "$mode live maxmemory" runtime_query node1 "$host" "$port" - CONFIG SET maxmemory 6gb
            runtime_expect OK "$mode live eviction policy" runtime_query node1 "$host" "$port" - CONFIG SET maxmemory-policy allkeys-lru
            runtime_expect OK "$mode persist memory changes" runtime_query node1 "$host" "$port" - CONFIG REWRITE
        fi
        runtime_config "$host" "$port" repl-backlog-size 524288000
        runtime_expect OK "$mode synthetic write" runtime_query node1 "$host" "$port" - SET docker:state snapshot
        runtime_expect OK "$mode manual SAVE" runtime_query node1 "$host" "$port" - SAVE
        runtime_node node1 snapshot-verify redis "$port"
        runtime_expect OK "$mode newer synthetic write" runtime_query node1 "$host" "$port" - SET docker:state unsaved
        runtime_node node1 stop redis "$port" KILL
        runtime_start node1 redis "$port" "$host" - 0.0.0.0
        runtime_expect snapshot "$mode RDB reload and stale RDB boundary" runtime_query node1 "$host" "$port" - GET docker:state
        if (( major >= 7 )); then
            runtime_config "$host" "$port" maxmemory 6442450944
            runtime_config "$host" "$port" maxmemory-policy allkeys-lru
            runtime_config "$host" "$port" save "$expected"
        fi
        runtime_node node1 stop redis "$port" KILL
        runtime_node node1 snapshot-move redis "$port"
        runtime_start node1 redis "$port" "$host" - 0.0.0.0
        runtime_expect '' "$mode missing RDB yields empty data" runtime_query node1 "$host" "$port" - GET docker:state
        runtime_node node1 stop redis "$port" KILL
        runtime_node node1 snapshot-restore redis "$port"
        runtime_start node1 redis "$port" "$host" - 0.0.0.0
        runtime_expect snapshot "$mode restored RDB recovers data" runtime_query node1 "$host" "$port" - GET docker:state
        runtime_node node1 reset redis "$port"
    done
}

runtime_loading() {
    local address=$1 auth
    local -a options
    for auth in - redis; do
        options=(--persistence=cache)
        if [[ $auth == redis ]]; then options+=(--password-file "$runtime_credentials/redis.pass"); fi
        runtime_node node1 prepare redis 3001 "${options[@]}"
        runtime_start node1 redis 3001 127.0.0.1 "$auth" 0.0.0.0
        runtime_expect OK 'disable RDB compression for load observation' runtime_query client "$address" 3001 "$auth" CONFIG SET rdbcompression no
        runtime_expect OK 'seed small synthetic load dataset' runtime_query client "$address" 3001 "$auth" EVAL \
            'for i=1,50 do redis.call("SET","docker:load:"..i,string.rep("x",4096)) end; return "OK"' 0
        runtime_expect OK 'save synthetic load dataset' runtime_query client "$address" 3001 "$auth" SAVE
        runtime_node node1 stop redis 3001 KILL
        runtime_node node1 start-slow-load redis 3001
        runtime_wait 12 "observe loading with auth=$auth" runtime_is LOADING runtime_query client "$address" 3001 "$auth" PING
        runtime_wait 25 "wait for ready with auth=$auth" runtime_is PONG runtime_query client "$address" 3001 "$auth" PING
        runtime_expect 50 'all keys loaded before ready' runtime_query client "$address" 3001 "$auth" DBSIZE
        printf 'PASS Redis protocol readiness after LOADING with auth=%s\n' "$auth"
        runtime_node node1 reset redis 3001
    done
}

runtime_ha_query() {
    local node=$1 role=$2 port auth
    shift 2
    if [[ $role == redis ]]; then port=3001; auth=$ha_redis_auth
    else port=30001; auth=$ha_sentinel_auth
    fi
    runtime_query client "${ha_ip[$node]}" "$port" "$auth" "$@"
}

runtime_ha_status() {
    local node=$1 status
    status=$(runtime_ha_query "$node" sentinel SENTINEL MASTER "$runtime_group") || return
    [[ $status == *"$2"* ]]
}

runtime_ha_replication() {
    local node=$1 master=$2 status
    status=$(runtime_ha_query "$node" redis INFO replication) || return
    if [[ $node == "$master" ]]; then
        [[ $status == *$'\nrole:master\n'* && $status == *$'\nconnected_slaves:2\n'* ]]
    else
        [[ $status == *$'\nrole:slave\n'* && $status == *$'\nmaster_link_status:up\n'* &&
            $status == *$'\nmaster_host:'"${ha_ip[$master]}"$'\n'* ]]
    fi
}

runtime_ha_quorum() {
    local response
    response=$(runtime_ha_query "$1" sentinel SENTINEL CKQUORUM "$runtime_group") || return
    [[ $response == "OK $2 usable Sentinels."* ]]
}

runtime_ha_agreement() {
    local master=$1 node
    for node in node1 node2 node3; do
        runtime_ha_quorum "$node" 3 || return
        runtime_ha_status "$node" $'\nnum-other-sentinels\n2\n' || return
        runtime_is "${ha_ip[$master]}"$'\n3001' runtime_ha_query "$node" sentinel \
            SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group" || return
    done
}

runtime_ha_healthy() {
    local master=$1 node
    for node in node1 node2 node3; do
        runtime_ha_replication "$node" "$master" || return
    done
}

runtime_ha_replica_failure() {
    local state
    runtime_node node2 stop redis 3001 KILL
    runtime_wait 20 'primary observes stopped replica' runtime_ha_info node1 'connected_slaves:1'
    runtime_start node2 redis 3001 127.0.0.1 "$ha_redis_auth" 0.0.0.0
    runtime_wait 30 'recover stopped replica' runtime_ha_healthy node1
    printf 'PASS replica process failure and recovery\n'

    runtime_node node2 stop sentinel 30001 KILL
    runtime_wait 20 'two Sentinels retain quorum' runtime_ha_quorum node1 2
    runtime_start node2 sentinel 30001 127.0.0.1 "$ha_sentinel_auth" 0.0.0.0
    runtime_wait 20 'Sentinel rejoins peers' runtime_ha_agreement node1
    runtime_expect "${ha_id[node2]}" 'Sentinel retains ID across restart' runtime_node node2 sentinel-id sentinel 30001

    runtime_expect OK 'save data before simulating quorum loss' runtime_ha_query node1 redis SAVE
    runtime_node node2 stop sentinel 30001 KILL
    runtime_node node3 stop sentinel 30001 KILL
    runtime_wait 20 'quorum-loss status' runtime_is NOQUORUM runtime_ha_query node1 sentinel SENTINEL CKQUORUM "$runtime_group"
    runtime_node node1 stop redis 3001 KILL
    runtime_wait 20 'remaining Sentinel detects failure without quorum' runtime_ha_status node1 $'\nflags\ns_down,master'
    state=$(runtime_ha_query node1 sentinel SENTINEL MASTER "$runtime_group")
    [[ $state != *'o_down'* ]]
    runtime_expect "${ha_ip[node1]}"$'\n3001' 'no primary change without quorum' \
        runtime_ha_query node1 sentinel SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group"
    runtime_ha_info node2 'role:slave'
    runtime_ha_info node3 'role:slave'
    # No promotion took place and the saved dataset is available on the original primary.
    runtime_start node1 redis 3001 127.0.0.1 "$ha_redis_auth" 0.0.0.0
    runtime_wait 30 'replication after quorum-loss recovery' runtime_ha_healthy node1
    runtime_start node2 sentinel 30001 127.0.0.1 "$ha_sentinel_auth" 0.0.0.0
    runtime_start node3 sentinel 30001 127.0.0.1 "$ha_sentinel_auth" 0.0.0.0
    runtime_wait 30 'restore quorum' runtime_ha_agreement node1
    printf 'PASS loss and restoration of Sentinel quorum\n'
}

runtime_ha_info() {
    local info
    info=$(runtime_ha_query "$1" redis INFO replication) || return
    [[ $info == *$'\n'"$2"$'\n'* ]]
}

runtime_ha_failover() {
    local scenario=$1 old=$2 node container start deadline detected=-1 promoted=-1 rediscovered=-1
    local primary='' lookup status index response fault_ms event_ms first_event_ms=-1
    local lost=0 ack=() after_key="redis:synthetic:docker:$1:reconnected"
    local writer=$ha_redis_auth discovery=$ha_sentinel_auth
    if [[ $writer == redis-ops ]]; then writer=redis-app; fi
    case $mode in E) discovery=- ;; G) discovery=redis-sentinel-client ;; esac
    local -a survivors=()
    for node in node1 node2 node3; do
        [[ $node == "$old" ]] || survivors+=("$node")
    done
    container=$(compose ps -q "$old")
    [[ -n $container ]]

    for ((index=1; index<=12; index++)); do
        if runtime_is OK runtime_query client "${ha_ip[$old]}" 3001 "$writer" SET "redis:synthetic:docker:$scenario:$index" "$index"; then
            ack+=("redis:synthetic:docker:$scenario:$index")
        else
            printf 'FAIL acknowledged-write sample before %s\n' "$scenario" >&2
            return 1
        fi
    done
    fault_ms=$(compose exec -T "${survivors[0]}" date -u +%s%3N | tr -d '\r')
    [[ $fault_ms =~ ^[0-9]+$ ]]
    start=$SECONDS
    case $scenario in
        process) runtime_node "$old" stop redis 3001 KILL ;;
        container) engine kill "$container" >/dev/null ;;
        partition) engine network disconnect "${TEST_PROJECT}_runtime" "$container" ;;
    esac
    response=$(runtime_query client "${ha_ip[$old]}" 3001 "$writer" SET "$after_key" stale)
    if [[ $response != REFUSED && $response != UNAVAILABLE ]]; then
        printf 'FAIL %s client expected cached primary to be unavailable\n' "$scenario" >&2
        return 1
    fi

    deadline=$((start + 55))
    while (( SECONDS < deadline )); do
        if (( detected < 0 )); then
            for node in "${survivors[@]}"; do
                status=$(runtime_ha_query "$node" sentinel SENTINEL MASTER "$runtime_group") || continue
                if [[ $status == *s_down* || $status == *o_down* ]]; then
                    detected=$((SECONDS - start))
                    break
                fi
            done
        fi
        for node in "${survivors[@]}"; do
            if runtime_ha_info "$node" 'role:master'; then
                primary=$node
                if (( promoted < 0 )); then promoted=$((SECONDS - start)); fi
                break
            fi
        done
        # The client asks a surviving Sentinel before writing, even during the outage.
        lookup=$(runtime_query client "${ha_ip[${survivors[0]}]}" 30001 "$discovery" SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group")
        if [[ -n $primary && $lookup == "${ha_ip[$primary]}"$'\n3001' ]] &&
            runtime_is OK runtime_query client "${ha_ip[$primary]}" 3001 "$writer" SET "$after_key" reconnected; then
            rediscovered=$((SECONDS - start))
            break
        fi
        sleep 0.25
    done
    if (( rediscovered < 0 )); then
        printf 'FAIL %s automatic failover/client reconnect (timeout)\n' "$scenario" >&2
        return 1
    fi
    for node in "${survivors[@]}"; do
        event_ms=$(runtime_node "$node" failure-detected-ms sentinel 30001 \
            "$runtime_group" "${ha_ip[$old]}" 3001 "$fault_ms") || continue
        [[ $event_ms =~ ^[0-9]+$ ]] || continue
        if (( first_event_ms < 0 || event_ms < first_event_ms )); then
            first_event_ms=$event_ms
        fi
    done
    if (( first_event_ms >= 0 )); then detected=$((first_event_ms / 1000)); fi
    runtime_expect reconnected "$scenario client read after rediscovery" runtime_query client "${ha_ip[$primary]}" 3001 "$writer" GET "$after_key"
    response=$(runtime_ha_query "$primary" redis MGET "${ack[@]}")
    if [[ -n $response && ! $response =~ ^([0-9]+$'\n')*[0-9]+$ ]]; then
        printf 'FAIL %s acknowledged-write verification did not return data\n' "$scenario" >&2
        return 1
    fi
    for ((index=1; index<=${#ack[@]}; index++)); do
        if ! grep -Fqx "$index" <<< "$response"; then lost=$((lost + 1)); fi
    done

    # Keep a fenced former primary unavailable until its upstream is explicitly set.
    # Containers run only an idle init, so engine start cannot revive Redis.
    if [[ $scenario == container ]]; then
        engine start "$container" >/dev/null
        runtime_is "${ha_ip[$old]}" runtime_address "$old"
    elif [[ $scenario == partition ]]; then
        runtime_node "$old" stop redis 3001 KILL
        runtime_node "$old" stop sentinel 30001 TERM
    fi
    runtime_node "$old" replace-upstream redis 3001 "${ha_ip[$primary]}" 3001
    if [[ $scenario == partition ]]; then
        engine network connect --ip "${ha_ip[$old]}" "${TEST_PROJECT}_runtime" "$container"
        runtime_is "${ha_ip[$old]}" runtime_address "$old"
    fi
    runtime_start "$old" redis 3001 127.0.0.1 "$ha_redis_auth" 0.0.0.0
    if [[ $scenario != process ]]; then
        runtime_start "$old" sentinel 30001 127.0.0.1 "$ha_sentinel_auth" 0.0.0.0
    fi
    runtime_wait 40 "$scenario replication restored" runtime_ha_healthy "$primary"
    if (( detected < 0 )); then detected=not-observed; fi
    printf 'METRIC %s Redis=%s Sentinel=%s detection_s=%s promotion_s=%s interruption_s=%s replication_restored_s=%s acknowledged=%s observed_lost=%s\n' \
        "$scenario" "$ha_redis_auth" "$ha_sentinel_auth" "$detected" "$promoted" "$rediscovered" \
        "$((SECONDS - start))" "${#ack[@]}" "$lost"
    runtime_wait 40 "$scenario Sentinel agreement" runtime_ha_agreement "$primary"
    runtime_expect reconnected "$scenario former primary rejoined and replicated client write" runtime_ha_query "$old" redis GET "$after_key"
    for node in node1 node2 node3; do
        if [[ $node == "$primary" ]]; then
            runtime_node "$node" check-primary redis 3001
        else
            runtime_node "$node" check-upstream redis 3001 "${ha_ip[$primary]}" 3001
        fi
        runtime_expect OK "$scenario $node Sentinel configuration flush" runtime_ha_query "$node" sentinel SENTINEL FLUSHCONFIG
        runtime_node "$node" check-monitor sentinel 30001 "$runtime_group" "${ha_ip[$primary]}" 3001
        runtime_expect "${ha_id[$node]}" "$scenario $node retained Sentinel ID" runtime_node "$node" sentinel-id sentinel 30001
    done
    printf 'PASS %s retained Redis roles and Sentinel topology on disk\n' "$scenario"
    runtime_expect OK "$scenario Redis configuration rewrite" runtime_ha_query "$primary" redis CONFIG REWRITE
    printf 'PASS %s failover and recovery Redis=%s Sentinel=%s\n' "$scenario" "$ha_redis_auth" "$ha_sentinel_auth"
    ha_primary=$primary
}

runtime_acl_permissions() {
    local mode=$1 host=${ha_ip[node1]} denied command
    if [[ $ha_redis_auth == redis-ops ]]; then
        runtime_expect OK "$mode application write" runtime_query client "$host" 3001 redis-app SET redis:synthetic:acl approved
        runtime_expect approved "$mode application read and Lua" \
            runtime_query client "$host" 3001 redis-app EVAL 'return redis.call("GET",KEYS[1])' 1 redis:synthetic:acl
        runtime_expect NOPERM "$mode app rejects unrelated key" \
            runtime_query client "$host" 3001 redis-app GET denied:acl
        runtime_expect WRONGPASS "$mode app rejects wrong password" runtime_query client "$host" 3001 wrong-app PING
        runtime_expect WRONGPASS "$mode app rejects replication password" runtime_query client "$host" 3001 repl-as-app PING
        runtime_expect NOAUTH "$mode Redis ACL requires auth" runtime_query client "$host" 3001 - PING
        runtime_expect PONG "$mode replica role health" runtime_query client "$host" 3001 redis-repl PING
        runtime_expect PONG "$mode monitor role health" runtime_query client "$host" 3001 redis-monitor PING
        for denied in 'ACL LIST' 'CONFIG SET save 1' 'CONFIG GET masterauth' 'FLUSHALL' 'SHUTDOWN NOSAVE' 'REPLICAOF NO ONE' \
            'SCRIPT FLUSH' 'SCRIPT KILL' 'PUBLISH __sentinel__:hello forbidden'; do
            read -ra command <<< "$denied"
            runtime_expect NOPERM "$mode app rejects $denied" runtime_query client "$host" 3001 redis-app "${command[@]}"
        done
        runtime_expect NOPERM "$mode replica role denies dataset commands" runtime_query client "$host" 3001 redis-repl GET redis:synthetic:acl
        runtime_expect NOPERM "$mode monitor role denies dataset commands" runtime_query client "$host" 3001 redis-monitor GET redis:synthetic:acl
        runtime_expect NOPERM "$mode monitor role denies other channels" runtime_query client "$host" 3001 redis-monitor SUBSCRIBE denied:acl
    fi
    local sentinel_client
    case $mode in
        E) sentinel_client=- ;;
        F|G|I)
            sentinel_client=redis-sentinel-client
            runtime_expect NOAUTH "$mode Sentinel ACL requires auth" runtime_query client "$host" 30001 - PING
            runtime_expect WRONGPASS "$mode client rejects peer password" runtime_query client "$host" 30001 peer-as-client PING
            runtime_expect PONG "$mode peer health" runtime_query client "$host" 30001 redis-sentinel-peer PING
            runtime_expect NOPERM "$mode peer denies discovery" \
                runtime_query client "$host" 30001 redis-sentinel-peer SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group" ;;
        *) return 0 ;;
    esac
    runtime_expect "$host"$'\n3001' "$mode Sentinel discovery" \
        runtime_query client "$host" 30001 "$sentinel_client" SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group"
    runtime_expect $'subscribe\n+switch-master\n1' "$mode Sentinel event subscription" \
        runtime_query client "$host" 30001 "$sentinel_client" SUBSCRIBE +switch-master
    for denied in 'SUBSCRIBE __sentinel__:hello' 'PUBLISH +switch-master forbidden' 'ACL LIST' \
        'SENTINEL CONFIG GET sentinel-pass' "SENTINEL FAILOVER $runtime_group"; do
        read -ra command <<< "$denied"
        runtime_expect NOPERM "$mode Sentinel client rejects $denied" \
            runtime_query client "$host" 30001 "$sentinel_client" "${command[@]}"
    done
}

runtime_ha() {
    local node scenario response mode
    local ha_redis_auth ha_sentinel_auth ha_primary
    local -A ha_ip=() ha_id=()
    local -a first_redis=() redis_auth=() sentinel_auth=()
    start_nodes node2 node3
    for node in node1 node2 node3; do
        ha_ip[$node]=$(runtime_address "$node")
        [[ -n ${ha_ip[$node]} ]]
        if [[ $node != node1 ]]; then runtime_initialize "$node"; fi
    done
    for node in node2 node3; do
        runtime_node node1 write-credentials | runtime_node "$node" read-credentials
    done
    for mode in A B C D E F G H I; do
        ha_primary=node1
        ha_redis_auth=-
        ha_sentinel_auth=-
        redis_auth=()
        sentinel_auth=()
        case $mode in
            B|D|I)
                ha_redis_auth=redis
                redis_auth=(--password-file "$runtime_credentials/redis.pass")
                sentinel_auth=(--redis-password-file "$runtime_credentials/redis.pass") ;;
            E|G|H)
                ha_redis_auth=redis-ops
                redis_auth=(--auth=acl --app-password-file "$runtime_credentials/app.pass"
                    --replication-password-file "$runtime_credentials/repl.pass"
                    --monitoring-password-file "$runtime_credentials/monitor.pass"
                    --ops-password-file "$runtime_credentials/redis-ops.pass")
                sentinel_auth=(--redis-auth=acl --redis-password-file "$runtime_credentials/monitor.pass") ;;
        esac
        case $mode in
            C|D|H)
                ha_sentinel_auth=sentinel
                sentinel_auth+=(--sentinel-password-file "$runtime_credentials/sentinel.pass") ;;
            E)
                ha_sentinel_auth=sentinel-ops
                sentinel_auth+=(--auth=none --ops-password-file "$runtime_credentials/sentinel-ops.pass") ;;
            F|G|I)
                ha_sentinel_auth=sentinel-ops
                sentinel_auth+=(--auth=acl --sentinel-password-file "$runtime_credentials/sentinel-client.pass"
                    --sentinel-peer-password-file "$runtime_credentials/sentinel-peer.pass"
                    --ops-password-file "$runtime_credentials/sentinel-ops.pass") ;;
        esac
        for node in node1 node2 node3; do
            first_redis=()
            if [[ $node != node1 ]]; then first_redis=("replicaof ${ha_ip[node1]} 3001"); fi
            runtime_node "$node" prepare redis 3001 "${first_redis[@]}" --persistence=cache "${redis_auth[@]}"
            runtime_start "$node" redis 3001 127.0.0.1 "$ha_redis_auth" 0.0.0.0
        done
        for node in node1 node2 node3; do
            runtime_node "$node" prepare sentinel 30001 "$runtime_group" "${ha_ip[node1]}" 3001 "${sentinel_auth[@]}"
            runtime_start "$node" sentinel 30001 127.0.0.1 "$ha_sentinel_auth" 0.0.0.0
            runtime_expect OK "$node Sentinel test detection interval" \
                runtime_ha_query "$node" sentinel SENTINEL SET "$runtime_group" down-after-milliseconds 3000
            runtime_expect OK "$node Sentinel initial config flush" \
                runtime_ha_query "$node" sentinel SENTINEL FLUSHCONFIG
            ha_id[$node]=$(runtime_node "$node" sentinel-id sentinel 30001)
            [[ ${ha_id[$node]} =~ ^[0-9a-f]{40}$ ]]
        done
        runtime_wait 40 'initial replication' runtime_ha_healthy node1
        runtime_wait 40 'first quorum and discovery' runtime_ha_agreement node1
        runtime_acl_permissions "$mode"
        response=$(runtime_ha_query node2 sentinel SENTINEL GET-MASTER-ADDR-BY-NAME "$runtime_group")
        [[ $response == "${ha_ip[node1]}"$'\n3001' ]]
        runtime_expect OK 'write through Sentinel-discovered primary' runtime_query client "${response%$'\n'*}" 3001 "$ha_redis_auth" SET docker:initial ready
        for node in node1 node2 node3; do
            runtime_wait 12 "$node reads consistent data" runtime_is ready runtime_ha_query "$node" redis GET docker:initial
        done
        printf 'PASS %s three-node replication, discovery and quorum Redis=%s Sentinel=%s\n' "$mode" "$ha_redis_auth" "$ha_sentinel_auth"

        case $mode in
            A|D|E|G)
                runtime_ha_replica_failure
                for scenario in process container partition; do
                    runtime_ha_failover "$scenario" "$ha_primary"
                done ;;
        esac
        for node in node1 node2 node3; do
            runtime_node "$node" reset sentinel 30001
            runtime_node "$node" reset redis 3001
        done
    done
}

run_runtime_tests() {
    local version=$1
    printf 'Testing Redis %s using production-generated configurations and real processes\n' "$version"
    runtime_single "$version"
    case $version in
        7.2.17|8.12.2) runtime_ha ;;
    esac
}
