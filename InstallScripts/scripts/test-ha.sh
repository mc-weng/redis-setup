#!/bin/sh
# One-shot check of the three-node Redis Setup deployment.
set +ax
set -uf
umask 077
ulimit -c 0 || exit 2
export LC_ALL=C
unset REDISCLI_AUTH FAKETTY pass val rp sp ap out

usage() {
    cat <<'EOF'
Usage: sh ./scripts/test-ha.sh <master-name> <node1-ip> <node2-ip> <node3-ip> [options]
Use the exact installed Sentinel master name (letters A-Z or a-z, digits, _, . or -).
Three distinct private or loopback IPv4 addresses, in any order.
Redis 3001, Sentinel 30001, quorum 2. An unknown group fails with exit 1.
Read-only unless --write-test requests temporary PREFIX:synthetic:ha:* keys.
  --acl-prefix PREFIX           Redis ACL write identity and namespace (default redis)
  --redis-password-file FILE    or --redis-ops-file FILE (redis-ops)
  --sentinel-password-file FILE or --sentinel-ops-file FILE (sentinel-ops)
  --app-password-file FILE      required only for ACL --write-test (PREFIX-app)
Use absolute, private, caller-owned files. Omit credentials for open services.
Exit 0 healthy, 1 failed or incomplete, 2 invalid input or missing prerequisite.
EOF
}
invalid() { printf 'FAIL %s\n' "$1" >&2; exit 2; }
fail() { printf 'FAIL %s\nResult: HA FAILED OR INCOMPLETE\n' "$1" >&2; exit 1; }
if [ "$#" = 1 ] && [ "$1" = --help ]; then usage; exit 0; fi
[ "$#" -ge 4 ] && [ "${4#--}" = "$4" ] || invalid 'Expected a Sentinel master name followed by three node addresses. See --help.'
group=$1
case $group in ''|*[!A-Za-z0-9_.-]*) invalid 'Invalid Sentinel master name. See --help.' ;; esac
shift
for tool in redis-cli timeout awk stat id realpath; do
    command -v "$tool" >/dev/null || invalid "Missing $tool"
done
nodes="$1 $2 $3"
for ip in "$1" "$2" "$3"; do
    case $ip in ''|*[!0-9.]*) invalid 'Invalid node address' ;; esac
    printf '%s\n' "$ip" | awk -F '[.]' '
        NF != 4 {exit 1}
        {for(i=1;i<=4;i++) if($i !~ /^(0|[1-9][0-9]?[0-9]?)$/ || $i>255) exit 1}
        !($1==10 || $1==127 || ($1==172 && $2>=16 && $2<=31) || ($1==192 && $2==168)) {exit 1}
    ' || invalid 'Expected private or loopback IPv4 addresses'
done
[ "$1" != "$2" ] && [ "$1" != "$3" ] && [ "$2" != "$3" ] || invalid 'Duplicate node'
shift 3
write=no
prefix=
rf= sf= af= ru= su=
while [ "$#" -gt 0 ]; do
    case $1 in
        --acl-prefix)
            [ -z "$prefix" ] || invalid 'Duplicate --acl-prefix'
            prefix=${2:-}
            case $prefix in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_-]*) invalid 'Invalid ACL prefix' ;; esac
            [ "${#prefix}" -le 47 ] || invalid 'ACL prefix exceeds 47 characters'
            shift 2; continue ;;
        --write-test) [ "$write" = no ] || invalid 'Duplicate --write-test'
            write=yes; shift; continue ;;
        --redis-password-file|--redis-ops-file)
            [ -z "$rf" ] || invalid 'Multiple Redis credentials'
            rf=${2:-}; [ "$1" != --redis-ops-file ] || ru=redis-ops ;;
        --sentinel-password-file|--sentinel-ops-file)
            [ -z "$sf" ] || invalid 'Multiple Sentinel credentials'
            sf=${2:-}; [ "$1" != --sentinel-ops-file ] || su=sentinel-ops ;;
        --app-password-file) [ -z "$af" ] || invalid 'Multiple application credentials'
            af=${2:-} ;;
        *) invalid 'Unsupported option. See --help.' ;;
    esac
    case ${2:-} in /*) shift 2 ;; *) invalid 'Expected an absolute credential file path' ;; esac
done
if [ "$write" = yes ] && [ -n "$ru" ]; then
    [ -n "$af" ] || invalid 'ACL writes require --app-password-file'
else
    [ -z "$prefix" ] || invalid '--acl-prefix requires Redis ACL --write-test'
    [ -z "$af" ] || invalid 'Use --app-password-file only with --redis-ops-file and --write-test'
fi

prefix=${prefix:-redis}

# Apply the installer password alphabet and path checks for a non-root caller.
uid=$(id -u) || invalid 'Cannot identify caller'
credential() (
    [ -n "$1" ] || exit 0
    [ "$(realpath -e -- "$1" 2>/dev/null)" = "$1" ] && [ -f "$1" ] && [ -r "$1" ] || exit 1
    dir=${1%/*}
    while [ -n "$dir" ]; do
        case $(stat -c '%u:%a' -- "$dir") in
            *[2367]?|*[2367]) exit 1 ;;
            0:*|"$uid":*) ;;
            *) exit 1 ;;
        esac
        dir=${dir%/*}
    done
    case $(stat -c '%u:%a' -- "$1") in "$uid":400|"$uid":600) ;; *) exit 1 ;; esac
    size=$(stat -c %s -- "$1") && [ "$size" -le 513 ] || exit 1
    val=; newline=1
    IFS= read -r val < "$1" || newline=0
    case $val in ''|*[!A-Za-z0-9._~!@%+=:,-]*) exit 1 ;; esac
    [ "${#val}" -le 512 ] && [ "$size" = "$((${#val} + newline))" ] || exit 1
    printf '%s' "$val"
)
rp=$(credential "$rf") || invalid 'Invalid or insecure Redis credential file'
sp=$(credential "$sf") || invalid 'Invalid or insecure Sentinel credential file'
ap=$(credential "$af") || invalid 'Invalid or insecure application credential file'

# Keep secrets on stdin. Capture stderr too: failed AUTH can precede a valid reply.
query() (
    host=$1; port=3001; format=--raw
    case $2 in
        redis) user=$ru; pass=$rp ;;
        sentinel) user=$su; pass=$sp; port=30001 ;;
        app) format=--json; user=; pass=$rp
            if [ -n "$ru" ]; then user=$prefix-app; pass=$ap; fi ;;
    esac
    shift 2
    op=$1
    [ -z "$user" ] || set -- --user "$user" "$@"
    [ -z "$pass" ] || set -- --askpass "$@"
    status=0
    out=$(printf '%s\n' "$pass" | timeout -k 1 2 redis-cli -e "$format" -d '|' -h "$host" -p "$port" "$@" 2>&1) || status=$?
    case $out in
        *WRONGPASS*|*NOAUTH*|*'AUTH failed'*) reason='authentication failed' ;;
        *NOPERM*) reason='permission denied' ;;
        *READONLY*) reason='read-only target' ;;
        *NOQUORUM*) reason='quorum unavailable' ;;
        *) if [ "$status" = 0 ] && [ -n "$out" ]; then printf '%s\n' "$out"; exit 0; fi
           reason='connection, timeout or command error' ;;
    esac
    printf 'FAIL %s:%s %s (%s)\n' "$host" "$port" "$op" "$reason" >&2
    exit 1
)

redis_state() {
    info=$(query "$1" redis INFO server replication memory persistence) || return 1
    cfg=$(query "$1" redis CONFIG GET maxmemory maxmemory-policy save appendonly bind protected-mode) || return 1
    printf '%s\n' "$info" | awk -v host="$1" -v primary="$primary" -v nodes="$nodes" -v cfg="$cfg" -v show="$2" -v write="$write" '
    function bad(msg) {print "FAIL " host ":3001 " msg > "/dev/stderr"; exit 1}
    {sub(/\r$/, ""); i=index($0,":"); if(i) f[substr($0,1,i-1)]=substr($0,i+1)}
    END {
        split(nodes,a," "); for(i in a) expected[a[i]]=1
        if(f["redis_version"] !~ /^(7\.2\.17|8\.12\.2)$/ || f["redis_mode"]!="standalone" ||
           length(f["run_id"])!=40 || f["run_id"] !~ /^[0-9a-f]+$/ ||
           f["master_failover_state"]!="no-failover") bad("unexpected release, mode or failover state")
        if(host==primary) {
            if(f["role"]!="master" || f["connected_slaves"]!="2") bad("expected primary with two replicas")
            for(i=0;i<2;i++){
                split(f["slave" i],r,","); peer=substr(r[1],4)
                if(r[1]!="ip=" peer || !expected[peer] || peer==host || seen[peer]++ ||
                   r[2]!="port=3001" || r[3]!="state=online") bad("unexpected or offline replica")
            }
        } else if(f["role"]!="slave" || f["master_host"]!=primary || f["master_port"]!="3001" ||
                  f["master_link_status"]!="up" || f["master_sync_in_progress"]!="0" ||
                  f["connected_slaves"]!="0") bad("wrong role, upstream, link or sync state")
        if(split(cfg,c,"[|]")!=12) bad("incomplete CONFIG GET")
        for(i=1;i<=12;i+=2) v[c[i]]=c[i+1]
        if(!("save" in v) || v["save"] !~ /^(3600 1 300 100 60 10000)?$/ || v["appendonly"]!="no" ||
           f["loading"]!="0" || f["aof_enabled"]!="0" || f["rdb_last_bgsave_status"]!="ok")
            bad("unexpected persistence, loading or failed snapshot")
        mode=v["save"]=="" ? "cache" : "RDB"
        if(v["bind"] !~ /^[0-9a-fA-F:. -]+$/ || v["protected-mode"] !~ /^(yes|no)$/ ||
           v["maxmemory"] !~ /^[0-9]+$/ || v["maxmemory-policy"] !~ /^[a-z0-9-]+$/ ||
           f["used_memory"] !~ /^[0-9]+$/ || f["used_memory_rss"] !~ /^[0-9]+$/) bad("invalid configuration or memory reply")
        offset=host==primary ? f["master_repl_offset"] : f["slave_repl_offset"]
        if(offset !~ /^[0-9]+$/ || length(f["master_replid"])!=40 ||
           f["master_replid"] !~ /^[0-9a-f]+$/) bad("missing replication identity or offset")
        if(show=="yes"){
            printf "PASS %s:3001 %s %s %s save=\"%s\" AOF=no bind=%s protected-mode=%s\n",host,
                (host==primary?"PRIMARY":"REPLICA"),f["redis_version"],mode,v["save"],v["bind"],v["protected-mode"]
            printf "  bytes used=%s RSS=%s maxmemory=%s policy=%s\n",f["used_memory"],f["used_memory_rss"],v["maxmemory"],v["maxmemory-policy"]
            if(!v["maxmemory"]) print "WARN unlimited maxmemory"
            else if(f["used_memory"]+0>=v["maxmemory"]+0) print "WARN used memory at or above maxmemory"
            if(write=="yes" && host==primary && v["maxmemory"]+0>0 &&
               v["maxmemory"]-f["used_memory"]<1048576) bad("less than 1 MiB free under maxmemory, refusing writes")
        }
        print f["redis_version"],mode,f["master_replid"],f["run_id"],offset
    }'
}

sentinel_state() {
    master=$(query "$1" sentinel SENTINEL MASTER "$group") || return 1
    replicas=$(query "$1" sentinel SENTINEL REPLICAS "$group") || return 1
    peers=$(query "$1" sentinel SENTINEL SENTINELS "$group") || return 1
    printf '%s\n' "$master" "$replicas" "$peers" |
    awk -F '[|]' -v ids="$ids" -v host="$1" -v primary="$primary" -v group="$group" '
    BEGIN {
        n=split(ids,a," ")
        for(i=1;i<=n;i+=3){redis[a[i]]=a[i+1]; sentinel[a[i]]=a[i+2]}
    }
    function check(   ip){
        ip=v["ip"]
        if(!(ip in redis) || seen[NR,ip]++) exit 1
        if(NR==3){
            if(ip==host || v["port"]!="30001" || v["flags"]!="sentinel" || v["runid"]!=sentinel[ip]) exit 1
        } else {
            if(v["port"]!="3001" || v["runid"]!=redis[ip] || v["role-reported"]!=v["flags"]) exit 1
            if(NR==1){
                # Force string comparison for distinct numeric names like 01 and 1.
                if(ip!=primary || (v["name"] "")!=(group "") || v["flags"]!="master" || v["quorum"]!="2" ||
                   v["num-slaves"]!="2" || v["num-other-sentinels"]!="2" || v["config-epoch"] !~ /^[0-9]+$/) exit 1
                print v["config-epoch"]
            } else if(ip==primary || v["flags"]!="slave" || v["master-link-status"]!="ok" ||
                      v["master-host"]!=primary || v["master-port"]!="3001") exit 1
        }
    }
    {
        if(NF%2 || $1!="name") exit 1
        records=0
        for(i=1;i<=NF;i+=2){
            if($i=="name"){
                if(records++) check()
                for(k in v) delete v[k]
            }
            if($i in v) exit 1
            v[$i]=$(i+1)
        }
        check()
        if(records!=(NR==1?1:2)) exit 1
    }
    END {if(NR!=3) exit 1}'
}

discover() {
    primary=
    for host in $nodes; do
        addr=$(query "$host" sentinel SENTINEL GET-MASTER-ADDR-BY-NAME "$group") || fail "$host cannot discover '$group'. Check the master name and Sentinel access."
        [ -n "$primary" ] || primary=${addr%|3001}
        case $primary in ''|*[!0-9.]*) fail 'Invalid primary address' ;; esac
        case " $nodes " in *" $primary "*) ;; *) fail 'Unknown primary' ;; esac
        [ "$addr" = "$primary|3001" ] || fail "$host Sentinel discovery disagreement or invalid port"
    done
}
# Compare two complete views, including live process identities and config epochs.
snapshot() {
    ids=; release=; epoch=; processes=
    discover
    nl='
'
    for host in $nodes; do
        state=$(redis_state "$host" "$1") || fail "$host Redis inspection"
        if [ "$1" = yes ]; then
            printf '%s\n' "${state%"$nl"*}"
            state=${state##*"$nl"}
        fi
        offset=${state##* }
        state=${state% *}
        if [ "$1" = yes ]; then
            [ "$host" != "$primary" ] || baseline=$offset
        else
            [ "$offset" -ge "$baseline" ] || fail "$host has not reached the initial primary offset"
        fi
        [ -n "$release" ] || release=${state% *}
        [ "${state% *}" = "$release" ] || fail 'Mixed releases, persistence modes or replication IDs'
        server=$(query "$host" sentinel INFO server sentinel) || fail "$host Sentinel INFO"
        pid=$(printf '%s\n' "$server" | awk -F: '
            {sub(/\r$/,""); f[$1]=$2}
            END {if(f["redis_mode"]!="sentinel" || f["sentinel_tilt"]!="0" ||
                     length(f["run_id"])!=40 || f["run_id"] !~ /^[0-9a-f]+$/) exit 1
                 print f["run_id"]}') || fail "$host invalid Sentinel or tilt mode"
        processes="$processes $pid"
        sid=$(query "$host" sentinel SENTINEL MYID) || fail "$host Sentinel identity"
        case $sid in *[!0-9a-f]*) fail 'Malformed Sentinel identity' ;; esac
        [ "${#sid}" = 40 ] || fail 'Incomplete Sentinel identity'
        case " $ids " in *" $sid "*|*" ${state##* } "*) fail 'Repeated process identity' ;; esac
        ids="$ids $host ${state##* } $sid"
    done
    for host in $nodes; do
        case $(query "$host" sentinel SENTINEL CKQUORUM "$group") in
            'OK 3 usable Sentinels. Quorum and failover authorization can be reached') ;;
            'OK 2 usable Sentinels.'*) fail "$host has quorum but degraded or unexpected voter count" ;;
            *) fail "$host quorum check failed" ;;
        esac
        current=$(sentinel_state "$host") || fail "$host:30001 check quorum=2, roles, flags, replica and peer endpoints and IDs"
        [ -n "$epoch" ] || epoch=$current
        [ "$current" = "$epoch" ] || fail 'Sentinel configuration epochs disagree'
    done
    view="$primary $epoch $release $ids $processes"
}

# JSON distinguishes a missing key from an empty string and a rejected NX.
wait_value() {
    for attempt in 1 2 3 4 5 6; do
        actual=$(query "$1" app GET "$2") || return 1
        [ "$actual" != "$3" ] || return 0
        case $actual in null|"\"$token\"") ;; *) return 1 ;; esac
        sleep 0.5
    done
    return 1
}

cleanup() {
    # The application ACL permits EVAL, GET and SET. Shorten only our own key atomically.
    failed=0
    for key in $owned; do
        result=$(query "$target" app EVAL 'local v=redis.call("GET",KEYS[1])
            if not v then return 0 end
            if v~=ARGV[1] then return -1 end
            redis.call("SET",KEYS[1],v,"XX","PX",1)
            return 1' 1 "$key" "$token") || result=error
        case $result in 0|1) ;; *) failed=1; continue ;; esac
        for host in $nodes; do wait_value "$host" "$key" null || failed=1; done
    done
    return "$failed"
}
finish() {
    status=$?
    trap - EXIT
    trap '' INT HUP TERM
    if [ -n "$owned" ]; then
        if cleanup; then echo 'PASS Test data cleanup'
        else echo 'FAIL Cleanup incomplete. Check primary and TTL.' >&2; status=1; fi
    fi
    exit "$status"
}
create() {
    discover
    [ "$primary" = "$target" ] || fail 'Primary changed during write test'
    # Track even an ambiguous timeout. A definite NX collision is never ours.
    previous=$owned
    owned="$1 $owned"
    reply=$(query "$target" app SET "$1" "$token" NX EX "$2") || fail 'Application SET'
    if [ "$reply" = null ]; then owned=$previous; fail 'Test key already exists'; fi
    [ "$reply" = '"OK"' ] && [ "$(query "$target" app GET "$1")" = "\"$token\"" ] || fail 'Application SET/GET'
}
functional() {
    target=$primary
    for host in $nodes; do
        [ "$(query "$host" app PING)" = '"PONG"' ] || fail "$host application authentication"
    done
    IFS= read -r nonce < /proc/sys/kernel/random/uuid &&
        IFS= read -r token < /proc/sys/kernel/random/uuid || invalid 'Linux random UUIDs unavailable'
    data=$prefix:synthetic:ha:$nonce
    owned=
    trap finish EXIT
    trap 'fail "Interrupted write test"' INT HUP TERM
    create "$data" 30
    echo 'PASS Application SET/GET'
    for host in $nodes; do
        [ "$host" = "$target" ] || wait_value "$host" "$data" "\"$token\"" || fail "$host replication"
    done
    echo 'PASS Replication verification (2/2)'
    create "$data:ttl" 2
    wait_value "$target" "$data:ttl" null || fail 'Key expiration'
    echo 'PASS Key expiration'
    if ! cleanup; then owned=; fail 'Cleanup incomplete. Check primary and TTL.'; fi
    owned=
    trap - EXIT INT HUP TERM
    echo 'PASS Test data cleanup'
}

echo 'Redis HA Health Check'
printf 'Master group: %s\n' "$group"
echo 'Scope: deployment snapshot only. No upstream, failover, rotation, migration, systemd or production qualification.'
[ "$write" = yes ] || echo 'SKIPPED Functional write test (read-only)'
r=0; s=0
for host in $nodes; do
    if [ "$(query "$host" redis PING)" = PONG ]; then r=$((r+1)); else echo "FAIL $host:3001 PING"; fi
    if [ "$(query "$host" sentinel PING)" = PONG ]; then s=$((s+1)); else echo "FAIL $host:30001 PING"; fi
done
echo "Redis connectivity ($r/3), Sentinel connectivity ($s/3)"
[ "$r$s" = 33 ] || fail 'Degraded connectivity'
snapshot yes
first=$view
echo "PASS Primary $primary, online replicas (2/2), Sentinel discovery, peers and quorum (3/3)"
if [ "$write" = yes ]; then functional; fi
snapshot no
[ "$first" = "$view" ] || fail 'Topology changed during check'
echo 'Result: HA HEALTHY'
