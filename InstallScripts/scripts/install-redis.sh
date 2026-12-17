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

# Shared host lifecycle for both roles. Only units backed by private metadata
# are managed. Ordinary uninstall retains instance state.
setup_dir() {
    if ! setup_exists "$1"; then
        mkdir -m "$2" -- "$1" || setup_die "Cannot create lifecycle directory $1."
    fi
    setup_root_path "$1" directory || setup_die "Unsafe lifecycle parent directory: $1."
    if [[ $2 == 0700 ]]; then
        [[ $(stat -c '%a' -- "$1") == 700 ]] || setup_die 'Lifecycle metadata directory must have mode 0700.'
    fi
}

setup_service_entry() {
    local database=$1 account=$2 entry status name number
    if entry=$(getent "$database" "$account"); then
        IFS=: read -r name _ number _ <<< "$entry"
        [[ $entry != *$'\n'* && $name == "$account" && $number =~ ^[1-9][0-9]*$ ]] ||
            setup_die "The $account $database entry must have a valid non-root ID."
        printf '%s\n' "$entry"
    else
        status=$?
        [[ $status == 2 && -z $entry ]] || setup_die "Cannot look up the $account $database entry."
    fi
}

setup_service_account() {
    local mode=$1 account=redis user group primary members login_shell groups password_status password_state
    if [[ $ROLE == sentinel ]]; then account=redis-sentinel; fi
    user=$(setup_service_entry passwd "$account") || exit 1
    group=$(setup_service_entry group "$account") || exit 1

    if [[ -z $group ]]; then
        [[ $mode == fresh && -z $user ]] ||
            setup_die "The dedicated $account service group is missing."
        groupadd --system -- "$account" || setup_die "Cannot create the $account service group."
        group=$(setup_service_entry group "$account") || exit 1
        [[ -n $group ]] || setup_die "Cannot resolve the new $account service group."
    fi
    IFS=: read -r _ _ SERVICE_GID members <<< "$group"
    [[ -z $members || $members == "$account" ]] ||
        setup_die "The $account service group contains other users."
    [[ $(getent group "$SERVICE_GID") == "$group" ]] ||
        setup_die "The $account group ID resolves to a different group."

    if [[ -z $user ]]; then
        [[ $mode == fresh ]] || setup_die "Retained instances require the existing $account service user."
        login_shell=/usr/sbin/nologin
        if [[ ! -x $login_shell ]]; then login_shell=/sbin/nologin; fi
        [[ -x $login_shell ]] || setup_die 'Cannot find an executable nologin shell.'
        useradd --system --gid "$SERVICE_GID" --no-create-home --home-dir /nonexistent \
            --shell "$login_shell" -- "$account" || setup_die "Cannot create the $account service user."
        user=$(setup_service_entry passwd "$account") || exit 1
        [[ -n $user ]] || setup_die "Cannot resolve the new $account service user."
    fi
    IFS=: read -r _ _ SERVICE_UID primary _ _ login_shell <<< "$user"
    [[ $primary == "$SERVICE_GID" && $(getent passwd "$SERVICE_UID") == "$user" ]] ||
        setup_die "The $account user must have a dedicated identity and the $account primary group."
    # A reverse NSS lookup may return the expected name even if a local alias exists.
    awk -F: -v account="$account" -v uid="$SERVICE_UID" -v gid="$SERVICE_GID" '
        FILENAME == "/etc/passwd" && $1 != account && ($3 == uid || $4 == gid) { exit 1 }
        FILENAME == "/etc/group" && $1 != account && $3 == gid { exit 1 }
    ' /etc/passwd /etc/group || setup_die "The $account service UID and group must be dedicated to that account."
    case "$login_shell" in
        /usr/sbin/nologin|/sbin/nologin|/bin/false|/usr/bin/false) ;;
        *) setup_die "The $account user has an interactive login shell." ;;
    esac
    [[ -x $login_shell ]] || setup_die "The $account non-login shell is unavailable."
    password_status=$(passwd -S "$account" 2>/dev/null) ||
        setup_die "Cannot verify that the $account login password is locked."
    read -r _ password_state _ <<< "$password_status"
    [[ $password_state == L || $password_state == LK ]] ||
        setup_die "The $account login password must be locked."
    groups=$(id -G -- "$account") || setup_die "Cannot verify the $account group memberships."
    [[ $groups == "$SERVICE_GID" ]] || setup_die "The $account user has supplementary groups."
    # Debian sudo can return zero even for an explicit denial. Fail closed on lookup errors.
    local policy status=0
    policy=$(LC_ALL=C sudo -n -l -U "$account" 2>&1) || status=$?
    [[ $status == [01] && $policy =~ ^"User $account is not allowed to run sudo on "[^[:space:]]+\.$ ]] ||
        setup_die "Cannot confirm that $account has no sudo privileges."
}

setup_unit_state() {
    local output key value status=0
    LOAD_STATE='' ACTIVE_STATE='' RESULT='' FRAGMENT='' DROP_INS='' UNIT_FILE_STATE='' MAIN_PID='' CONTROL_PID='' CONTROL_GROUP=''
    local -a options=()
    if [[ ${purging:-no} == yes ]]; then options=(--all); fi
    output=$(systemctl show --no-pager "${options[@]}" -p LoadState -p ActiveState -p FragmentPath \
        -p Result -p DropInPaths -p UnitFileState -p MainPID -p ControlPID -p ControlGroup -- "$NAME.service" 2>/dev/null) || status=$?
    while IFS='=' read -r key value; do
        case "$key" in
            LoadState) LOAD_STATE=$value ;;
            ActiveState) ACTIVE_STATE=$value ;;
            Result) RESULT=$value ;;
            FragmentPath) FRAGMENT=$value ;;
            DropInPaths) DROP_INS=$value ;;
            UnitFileState) UNIT_FILE_STATE=$value ;;
            MainPID) MAIN_PID=$value ;;
            ControlPID) CONTROL_PID=$value ;;
            ControlGroup) CONTROL_GROUP=$value ;;
        esac
    done <<< "$output"
    [[ -n $LOAD_STATE && -n $ACTIVE_STATE ]] || setup_die 'Cannot determine the systemd unit state.'
    if [[ ${purging:-no} == yes ]]; then
        [[ ( $status == 0 || ( $status == 4 && $LOAD_STATE == not-found ) ) &&
           $MAIN_PID =~ ^[0-9]+$ && $CONTROL_PID =~ ^[0-9]+$ ]] ||
            setup_die 'Cannot verify systemd process state.'
        for key in LoadState ActiveState FragmentPath DropInPaths UnitFileState MainPID ControlPID ControlGroup; do
            [[ $(grep -c "^$key=" <<< "$output") == 1 ]] || setup_die "Incomplete systemd state: $key."
        done
    fi
}

setup_no_unit() {
    [[ $LOAD_STATE == not-found && $ACTIVE_STATE == inactive && -z $FRAGMENT &&
        -z $DROP_INS && -z $UNIT_FILE_STATE ]] ||
        setup_die 'Existing systemd unit, override, or active service is outside this operation.'
}

setup_owned_unit() {
    setup_root_path "$UNIT" file && cmp -s -- "$UNIT" "$META/unit.service" &&
        [[ $LOAD_STATE == loaded && $FRAGMENT == "$UNIT" && -z $DROP_INS ]] ||
        setup_die 'Installed unit differs from the saved unit or has systemd overrides.'
}

setup_stopped() {
    [[ ( $ACTIVE_STATE == inactive || $ACTIVE_STATE == failed ) && $MAIN_PID == 0 && $CONTROL_PID == 0 ]]
}

setup_empty_cgroup() (
    local group=$1 root events file pid
    [[ -n $group ]] || return 0
    [[ $group == /* && $group != / && $group != */../* && $group != */.. ]] || return 1
    root=/sys/fs/cgroup
    if [[ -e $root/cgroup.controllers ]]; then
        [[ -d $root$group ]] || return 0
        events=$root$group/cgroup.events
        grep -Fxq 'populated 0' -- "$events" 2>/dev/null || [[ ! -d $root$group ]]
    else
        root=$root/systemd
        [[ -d $root ]] || return 1
        shopt -s globstar nullglob
        for file in "$root$group"/**/cgroup.procs; do
            [[ -r $file ]] || return 1
            if IFS= read -r pid < "$file"; then return 1; fi
        done
    fi
)

setup_retained_help() {
    local label=Sentinel warning=''
    if [[ $ROLE == redis ]]; then
        label=Redis
        warning=$'\nWARNING: Purge permanently deletes this Redis instance\'s data.'
    fi
    setup_die "$label $PORT has retained configuration.
Restore: sudo sh ./scripts/install-$ROLE.sh $PORT
Start fresh: sudo sh ./scripts/uninstall-$ROLE.sh $PORT --purge$warning"
}

setup_check_purge() {
    if setup_exists "$META_ROOT/.purge-$NAME" || setup_exists "$META_ROOT/.purge-$NAME.done"; then
        setup_die "Purge incomplete. Retry: sudo sh ./scripts/uninstall-$ROLE.sh $PORT --purge"
    fi
}

setup_metadata() {
    setup_check_purge
    setup_root_path "$META_ROOT" directory && [[ $(stat -c '%a' -- "$META_ROOT") == 700 ]] &&
        setup_root_path "$META" directory && [[ $(stat -c '%a' -- "$META") == 700 ]] &&
        setup_root_path "$META/version" file && setup_root_path "$META/unit.service" file ||
        setup_die 'Retained instance has incomplete or unsafe lifecycle metadata.'
    if setup_exists "$META/pending-start"; then
        setup_root_path "$META/pending-start" file || setup_die 'Unsafe first-start marker.'
    fi
}

setup_legacy_guard() {
    local path
    for path in "$STATE_ROOT/$NAME.conf" "/run/$NAME.pid" "/run/redis/$NAME.pid"; do
        if setup_exists "$path"; then setup_die 'Legacy configuration or PID path exists. Existing state was preserved.'; fi
    done
    if [[ $ROLE == redis ]]; then
        for path in "$STATE_ROOT"/{snapshot,}/{"dump_$PORT.rdb","dumb_$PORT.rdb",dump.rdb,appendonly.aof,appendonlydir}; do
            if setup_exists "$path"; then setup_die 'Legacy Redis persistence path exists. Existing state was preserved.'; fi
        done
    fi
}

setup_service_path() {
    local path=$1 kind=$2 owner group mode
    [[ ! -L $path ]] || return 1
    if [[ $kind == directory ]]; then [[ -d $path ]] || return 1
    else [[ -f $path ]] || return 1
    fi
    read -r owner group mode < <(stat -c '%u %g %a' -- "$path") || return 1
    [[ $owner == "$SERVICE_UID" && $group == "$SERVICE_GID" && $mode =~ ^[0-7]{3,4}$ ]] || return 1
    if [[ $kind == directory ]]; then
        (( (8#$mode & 0022) == 0 && (8#$mode & 0700) == 0700 ))
    else
        (( (8#$mode & 0037) == 0 && (8#$mode & 0600) == 0600 ))
    fi
}

setup_service_access() {
    local flag=$1 path=$2 action=$3 display=${4:-$2}
    setpriv --reuid "$SERVICE_UID" --regid "$SERVICE_GID" --clear-groups --no-new-privs \
        /usr/bin/test "$flag" "$path" ||
        setup_die "The $ROLE service account cannot $action $display."
}

setup_service_traverse() {
    local path=$1 parent=${1%/*}
    if [[ $path != / ]]; then setup_service_traverse "${parent:-/}"; fi
    setup_service_access -x "$path" traverse
}

setup_instance_parents() {
    setup_dir "$STATE_ROOT" 0755
    setup_dir "$LOG_ROOT" 0755
    setup_service_traverse "$STATE_ROOT"
    setup_service_traverse "$LOG_ROOT"
}

setup_instance_access() (
    # Inherit a working directory inside private staging as the service UID.
    cd -- "$1" || setup_die "Cannot inspect data directory $INSTANCE."
    setup_service_access -x . traverse "$INSTANCE"
    setup_service_access -w . write "$INSTANCE"
    setup_service_access -r "./$NAME.conf" read "$CONFIG"
    if [[ -n ${3:-} ]]; then
        # Inspect only managed identity fields, never print the credential-bearing configuration.
        setpriv --reuid "$SERVICE_UID" --regid "$SERVICE_GID" --clear-groups --no-new-privs \
            awk -v p="$3" -v role="$ROLE" '
            function token(v) { if (v ~ /^".*"$/) return substr(v,2,length(v)-2); return v }
            /^[[:space:]]*#/ {next}
            $1 ~ /["\047]/ || tolower($1) ~ /^(include|aclfile)$/ {exit 1}
            tolower($1)=="user" {
                u=token($2)
                if (++users[u]>1 || NF<3) exit 1
                if (u!="default" && u!=role "-ops") count++
                if (u==p "-app") {
                    for (i=3;i<=NF;i++) {
                        if ($i ~ /^~/) {
                            if (++keys>1 || $i!="~" p ":synthetic:*") exit 1
                        } else if ($i ~ /^(allkeys|%|\()/ || (keys && $i ~ /^(reset|resetkeys)$/)) exit 1
                    }
                    if (!keys) exit 1
                }
            }
            tolower($1)=="masteruser" {if (++master>1 || NF!=2 || token($2)!=p "-repl") exit 1}
            tolower($1)=="sentinel" {
                if ($2 ~ /["\047]/) exit 1
                if (tolower($2)=="auth-user" && (++monitor>1 || NF!=4 || token($4)!=p "-monitor")) exit 1
                if (tolower($2)=="sentinel-user" && (++peer>1 || NF!=3 || token($3)!=p "-sentinel-peer")) exit 1
            }
            END {
                if (role=="redis") {
                    if (!master || count!=3 || !users[p "-app"] || !users[p "-repl"] ||
                        !users[p "-monitor"] || !users["redis-ops"]) exit 1
                } else if ((!monitor && !peer) || count!=2*peer ||
                           (peer && (!users[p "-sentinel-client"] || !users[p "-sentinel-peer"] ||
                                     !users["sentinel-ops"]))) exit 1
            }' "./$NAME.conf" || setup_die 'Conflicting or ambiguous retained --acl-prefix. No changes made.'
    fi
    if [[ -n ${2:-} ]]; then
        local stored
        stored=$(setpriv --reuid "$SERVICE_UID" --regid "$SERVICE_GID" --clear-groups --no-new-privs \
            awk '/^[[:space:]]*#/ { next }
            $1 ~ /["\047]/ || tolower($1) == "include" { exit 1 }
            tolower($1) == "maxmemory" {
                if (++seen > 1 || NF != 2) exit 1
                print $2
            } END { if (seen != 1) exit 1 }' "./$NAME.conf") ||
            setup_die 'Cannot verify a single retained maxmemory directive. Reinstall with PORT only.'
        [[ $(setup_memory_bytes "$stored") == "$2" ]] ||
            setup_die '--maxmemory conflicts with the retained configuration. No changes made.'
    fi
)

setup_start_error() {
    setup_die "$NAME $1. Configuration and data were retained. Check systemctl show -p ActiveState -p Result $NAME.service and $LOG. Verify the data and role before explicitly starting the unit."
}

setup_existing_status() {
    case "$ACTIVE_STATE:$RESULT" in
        active:success)
            rm -f -- "$META/pending-start"
            printf '%s is already installed and running.\n' "$NAME"
            ;;
        inactive:success)
            if setup_exists "$META/pending-start"; then
                setup_start_error 'did not complete its first start'
            fi
            printf '%s is already installed and stopped.\n' "$NAME"
            ;;
        failed:*|inactive:*) setup_start_error 'has a failed service' ;;
        *) setup_start_error "has an unexpected service state ($ACTIVE_STATE)" ;;
    esac
}

setup_forget_failure() {
    if [[ $ACTIVE_STATE == failed || ( -n $RESULT && $RESULT != success ) ]]; then
        systemctl reset-failed -- "$NAME.service" >/dev/null 2>&1 ||
            setup_die "Cannot clear the stopped unit's failure state: $NAME.service."
    fi
}

setup_lifecycle_cleanup() {
    setup_cleanup_stage
    if [[ -n ${RENDER_STAGE:-} ]]; then rm -rf -- "$RENDER_STAGE"; fi
    if [[ -n ${UNIT_STAGE:-} ]]; then rm -rf -- "$UNIT_STAGE"; fi
    if [[ -n ${LOG_STAGE:-} ]]; then rm -rf -- "$LOG_STAGE"; fi
}

setup_install() {
    setup_init "$1"
    shift
    (( $# )) || setup_usage
    setup_paths "$1"
    shift
    setup_lock
    setup_version
    setup_root_path /usr/local/bin/redis-cli file && [[ -x /usr/local/bin/redis-cli ]] ||
        setup_die 'A trusted /usr/local/bin/redis-cli is required for service readiness.'
    if setup_exists "$STATE_ROOT"; then
        setup_root_path "$STATE_ROOT" directory || setup_die "Unsafe instance parent directory: $STATE_ROOT."
    fi
    if setup_exists "$META_ROOT"; then
        setup_root_path "$META_ROOT" directory && [[ $(stat -c '%a' -- "$META_ROOT") == 700 ]] ||
            setup_die 'Unsafe lifecycle metadata directory.'
    fi
    if setup_exists "$LOG_ROOT"; then
        setup_root_path "$LOG_ROOT" directory || setup_die "Unsafe log parent directory: $LOG_ROOT."
    fi
    setup_root_path "$UNIT_ROOT" directory || setup_die 'Unsafe systemd unit directory.'
    setup_unit_state
    setup_legacy_guard

    local retained=false listeners requested_memory='' requested_prefix='' retained_dir
    setup_check_purge
    if setup_exists "$META"; then
        retained=true
        setup_metadata
        cmp -s -- "$META/version" <(printf '%s\n' "$VERSION") ||
            setup_die 'Retained instance requires the same installed Redis version.'
        while (( $# )); do
            [[ $# -ge 2 && ( $MAJOR == 7 || $MAJOR == 8 ) ]] ||
                setup_retained_help
            case $1 in
                --maxmemory)
                    [[ $ROLE == redis && -z $requested_memory ]] || setup_retained_help
                    requested_memory=$(setup_memory_bytes "$2") || exit 1 ;;
                --acl-prefix)
                    [[ -z $requested_prefix ]] || setup_die 'Specify --acl-prefix only once.'
                    setup_check_prefix "$2"
                    requested_prefix=$2 ;;
                *) setup_retained_help ;;
            esac
            shift 2
        done
        setup_service_account retained
        retained_dir=$INSTANCE
        if setup_exists "$META/pending-instance"; then
            ! setup_exists "$UNIT" && ! setup_exists "$INSTANCE" ||
                setup_die 'Pending instance conflicts with an existing instance or unit.'
            setup_no_unit
            retained_dir=$META/pending-instance
        fi
        setup_service_path "$retained_dir" directory ||
            setup_die "Retained instance directory is missing or unsafe: $INSTANCE."
        setup_service_path "$retained_dir/$NAME.conf" file ||
            setup_die "Retained configuration is missing or unsafe: $CONFIG."
        setup_instance_access "$retained_dir" "$requested_memory" "$requested_prefix" || exit 1
        setup_instance_parents
        if [[ $retained_dir != "$INSTANCE" ]]; then
            setup_publish "$retained_dir" "$INSTANCE"
        fi
        if setup_exists "$LOG"; then
            setup_service_path "$LOG" file || setup_die "Retained log has unsafe ownership or permissions: $LOG."
        fi
        if setup_exists "$UNIT"; then
            if [[ $LOAD_STATE == not-found && $ACTIVE_STATE == inactive && -z $FRAGMENT && -z $DROP_INS ]] &&
                setup_root_path "$UNIT" file && cmp -s -- "$UNIT" "$META/unit.service"; then
                systemctl daemon-reload || setup_die 'Cannot reload systemd after prior unit publication.'
                setup_unit_state
            fi
            setup_owned_unit
            case "$UNIT_FILE_STATE" in
                disabled|enabled|enabled-runtime) ;;
                *) setup_die 'Managed unit has unexpected registration state.' ;;
            esac
            setup_service_access -w "$LOG" write
            setup_existing_status
            return
        else
            setup_no_unit
        fi
    else
        setup_no_unit
        if setup_exists "$INSTANCE" || setup_exists "$UNIT" || setup_exists "$LOG" ||
            setup_exists "/run/$NAME"; then
            setup_die 'Existing instance, runtime, unit, or log path has no managed marker.'
        fi
    fi

    trap setup_lifecycle_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $retained == false ]]; then
        listeners=$(ss -H -ltn "sport = :$PORT") || setup_die 'Cannot check whether the port is in use.'
        [[ -z $listeners ]] || setup_die 'Port is already in use.'
        RENDER_STAGE=$(mktemp -d -- "${LOCK%/*}/.redis-setup.XXXXXXXX") ||
            setup_die 'Cannot create private configuration staging directory.'
        setup_render "$RENDER_STAGE" "$@"
        if grep -Fxq 'crash-log-enabled no' "$RENDER_STAGE/$NAME.conf"; then
            setup_acl_host_diagnostics
        fi
        setup_service_account fresh
        setup_instance_parents
        setup_dir "$META_ROOT" 0700
        STAGE=$(mktemp -d -- "$META_ROOT/.stage.XXXXXXXX")
        mkdir -m 0700 -- "$STAGE/metadata"
        mkdir -m 0750 -- "$STAGE/metadata/pending-instance"
        install -o "$SERVICE_UID" -g "$SERVICE_GID" -m 0600 -- "$RENDER_STAGE/$NAME.conf" "$STAGE/metadata/pending-instance/$NAME.conf"
        chown "$SERVICE_UID:$SERVICE_GID" -- "$STAGE/metadata/pending-instance"
        setup_instance_access "$STAGE/metadata/pending-instance"
        install -m 0600 -- "$RENDER_STAGE/$NAME.service" "$STAGE/metadata/unit.service"
        printf '%s\n' "$VERSION" > "$STAGE/metadata/version"
        : > "$STAGE/metadata/pending-start"
        setup_publish "$STAGE/metadata" "$META"
        setup_publish "$META/pending-instance" "$INSTANCE"
    fi
    if ! setup_exists "$LOG"; then
        LOG_STAGE=$(mktemp -d -- "$LOG_ROOT/.redis-setup.XXXXXXXX")
        install -o "$SERVICE_UID" -g "$SERVICE_GID" -m 0600 -- /dev/null "$LOG_STAGE/$NAME.log"
        setup_publish "$LOG_STAGE/$NAME.log" "$LOG"
    fi
    setup_service_access -w "$LOG" write
    if ! setup_exists "$UNIT"; then
        UNIT_STAGE=$(mktemp -d -- "$UNIT_ROOT/.redis-setup.XXXXXXXX")
        install -m 0644 -- "$META/unit.service" "$UNIT_STAGE/$NAME.service"
        setup_publish "$UNIT_STAGE/$NAME.service" "$UNIT"
    fi

    systemctl daemon-reload || setup_die 'systemd reload failed. Instance state was retained.'
    setup_unit_state
    setup_owned_unit
    [[ $UNIT_FILE_STATE == disabled ]] || setup_die 'Managed unit has unexpected boot enablement.'
    if [[ $retained == true ]]; then
        setup_stopped || setup_die 'Restored unit did not remain stopped.'
        if setup_exists "$META/pending-start"; then
            setup_start_error 'was registered after an interrupted installation and remains stopped'
        fi
        printf '%s was restored and remains stopped. Verify its data and role before starting.\nsudo systemctl start %s.service\n' "$NAME" "$NAME"
        return
    fi
    systemctl start -- "$NAME.service" >/dev/null 2>&1 ||
        setup_start_error 'did not start or pass readiness'
    systemctl is-active --quiet -- "$NAME.service" ||
        setup_start_error 'did not remain active'
    rm -f -- "$META/pending-start"
    printf '%s is running.\n' "$NAME"
}

# Internal migration helper. A root-owned pending unit lets the same operation
# finish after interruption between the installed and retained unit updates.
setup_reconcile_readiness() (
    local role=$1 port=$2 bind bind_key pending candidate stage=''
    [[ $role == redis || $role == sentinel ]] || setup_die 'Invalid readiness role.'
    setup_init "$role"
    setup_paths "$port"
    setup_lock
    setup_version
    [[ $MAJOR == 7 || $MAJOR == 8 ]] || setup_die 'ACL readiness requires Redis v7 or v8.'
    setup_acl_host_diagnostics
    setup_metadata
    cmp -s -- "$META/version" <(printf '%s\n' "$VERSION") ||
        setup_die 'Readiness migration requires the retained Redis release.'
    setup_service_account retained
    setup_service_path "$CONFIG" file || setup_die 'Managed instance config is unsafe.'
    setup_root_path "$UNIT" file && setup_root_path "$UNIT_ROOT" directory ||
        setup_die 'Installed unit is unsafe.'
    setup_unit_state
    [[ $LOAD_STATE == loaded && $FRAGMENT == "$UNIT" && -z $DROP_INS ]] ||
        setup_die 'Readiness migration requires the managed unit without overrides.'

    pending=$META/readiness-unit.pending
    STAGE=$(mktemp -d -- "$META/.readiness.XXXXXXXX") || setup_die 'Cannot stage readiness migration.'
    trap 'setup_cleanup_stage; if [[ -n $stage ]]; then rm -f -- "$stage"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! setup_exists "$pending"; then
        setup_owned_unit
        bind=$(LC_ALL=C awk '
            tolower($1) == "bind" { if (NF != 2 || ++seen > 1) exit 1; value = $2 }
            END { if (seen != 1) exit 1; print value }
        ' "$CONFIG") || setup_die 'Managed instance requires a single bind address for readiness.'
        bind_key=$(setup_ip_key "$bind") || setup_die 'Managed readiness requires an IPv4 or IPv6 bind literal.'
        setup_readiness_command "$bind" "$bind_key" > "$STAGE/probe"
        candidate=$STAGE/unit
        awk -v probe="$STAGE/probe" '
            /^\[Service\]$/ { in_service = 1; print; print "LimitCORE=0"; next }
            /^\[/ { in_service = 0 }
            in_service && /^LimitCORE=/ { if ($0 != "LimitCORE=0") invalid = 1; next }
            in_service && /^ExecStartPost=/ {
                count++;
                while ((getline line < probe) > 0) print line;
                close(probe);
                while ($0 ~ /\\$/ && getline > 0) {}
                next;
            }
            { print }
            END { if (count != 1 || invalid) exit 1; }
        ' "$META/unit.service" > "$candidate" || setup_die 'Retained readiness definition is unsupported.'
        setup_publish "$candidate" "$pending"
    fi
    setup_root_path "$pending" file || setup_die 'Pending readiness unit is unsafe.'
    if ! cmp -s -- "$UNIT" "$pending"; then
        cmp -s -- "$UNIT" "$META/unit.service" || setup_die 'Installed unit diverged during readiness migration.'
        stage=$(mktemp -- "$UNIT_ROOT/.redis-readiness.XXXXXXXX") || setup_die 'Cannot stage installed unit.'
        install -m 0644 -- "$pending" "$stage" && mv -fT -- "$stage" "$UNIT" ||
            setup_die 'Cannot publish installed readiness unit.'
        stage=''
    fi
    install -m 0600 -- "$pending" "$STAGE/retained" && mv -fT -- "$STAGE/retained" "$META/unit.service" ||
        setup_die 'Cannot publish retained readiness unit.'
    systemctl daemon-reload || setup_die 'Cannot reload systemd after readiness migration.'
    setup_unit_state
    setup_owned_unit
    rm -f -- "$pending"
)

# Purge accepts only the layout produced by this toolkit. Never follow paths
# from a config, delete by wildcard, or traverse a service-owned subtree.
setup_purge_paths() {
    local path
    for path in / /opt /var /var/log /etc /etc/systemd /run "$STATE_ROOT" "$LOG_ROOT" "$UNIT_ROOT" "$META_ROOT"; do
        setup_root_path "$path" directory || setup_die "Unsafe purge parent: $path."
    done
    [[ $(stat -c %a -- "$META_ROOT") == 700 ]] || setup_die 'Unsafe lifecycle permissions.'
    if setup_exists "$META"; then
        setup_root_path "$META" directory && [[ $(stat -c %a -- "$META") == 700 ]] ||
            setup_die 'Unsafe instance metadata.'
    fi
    # Device numbers alone cannot detect same-filesystem bind mounts.
    awk -v data="$INSTANCE" -v meta="$META" -v logfile="$LOG" -v unit="$UNIT" -v pending="$marker" \
        -v state="$STATE_ROOT" -v root="$META_ROOT" -v logs="$LOG_ROOT" -v units="$UNIT_ROOT" '
        $5==units {exit 1}
        $5==state || $5==root || $5==logs || $5==data || index($5,data "/")==1 ||
        $5==meta || index($5,meta "/")==1 || $5==logfile || $5==unit || $5==pending || $5==pending ".done" {exit 1}
        END {if (!NR) exit 1}' /proc/self/mountinfo || setup_die 'Cannot confirm safe purge mount boundaries.'
    setup_legacy_guard
}

setup_purge_contents() (
    local directory=$1 entry
    shift
    shopt -s dotglob nullglob
    for entry in "$directory"/*; do
        local allowed
        for allowed in "$@"; do
            if [[ $entry == "$directory/$allowed" ]]; then continue 2; fi
        done
        setup_die "Unexpected contents in $directory. Inspect before retrying."
    done
)

setup_purge_file() {
    local path=$1 owner=$2
    if [[ $owner == root ]]; then
        setup_root_path "$path" file || setup_die "Unsafe lifecycle file: $path."
    else
        setup_service_path "$path" file || setup_die "Unsafe instance file: $path."
    fi
    [[ $(stat -c %h -- "$path") == 1 ]] || setup_die "Unexpected hard link: $path."
}

setup_purge_identity() {
    local bind key network='' acl_hardening=no
    setup_metadata
    setup_purge_contents "$META" version unit.service pending-start || exit 1
    setup_purge_file "$META/version" root
    setup_purge_file "$META/unit.service" root
    if setup_exists "$META/pending-start"; then setup_purge_file "$META/pending-start" root; fi
    if setup_exists "$UNIT"; then setup_purge_file "$UNIT" root; fi
    cmp -s -- "$META/version" <(printf '%s\n' "$VERSION") ||
        setup_die 'Cannot verify the retained Redis release.'
    setup_service_path "$INSTANCE" directory || setup_die 'Unsafe instance directory.'
    setup_purge_contents "$INSTANCE" "$NAME.conf" "$snapshot" || exit 1
    setup_purge_file "$CONFIG" service
    if setup_exists "$LOG"; then setup_purge_file "$LOG" service; fi
    if [[ -n $snapshot ]] && setup_exists "$INSTANCE/$snapshot"; then
        setup_purge_file "$INSTANCE/$snapshot" service
        setpriv --reuid "$SERVICE_UID" --regid "$SERVICE_GID" --clear-groups --no-new-privs \
            head -c 9 -- "$INSTANCE/$snapshot" | grep -Eq '^REDIS[0-9]{4}$' ||
            setup_die 'Unrecognized Redis snapshot.'
    fi

    # Read as the service identity. Only the validated bind address leaves awk.
    bind=$(setpriv --reuid "$SERVICE_UID" --regid "$SERVICE_GID" --clear-groups --no-new-privs \
        awk -v role="$ROLE" -v name="$NAME" -v port="$PORT" -v dump="$snapshot" '
        BEGIN {
            want["port"]=port; want["pidfile"]="/run/" name "/" role ".pid"
            want["logfile"]="/var/log/redis/" name ".log"; want["dir"]="/opt/redis/" name
            if (role=="redis") want["dbfilename"]=dump
        }
        /^[[:space:]]*#/ || !NF {next}
        {
            k=tolower($1); v=$2
            if (v ~ /^".*"$/) v=substr(v,2,length(v)-2)
            if ($1 ~ /["\047]/ || k=="include" || k=="aclfile" || (k=="appendonly" && v!="no")) exit 1
            if (k in want && (NF!=2 || ++seen[k]!=1 || v!=want[k])) exit 1
            if (k=="bind") {if (NF!=2 || bind!="") exit 1; bind=v}
            if (k=="sentinel" && tolower($2)=="monitor") monitors++
        }
        END {
            for (k in want) if (!seen[k] && !(role=="sentinel" && k=="dir")) exit 1
            if (bind=="" || monitors+0!=(role=="sentinel")) exit 1
            print bind
        }' "$CONFIG") || setup_die 'Cannot verify managed configuration identity.'
    key=$(setup_ip_key "$bind") || setup_die 'Cannot verify managed bind address.'
    # Reconstruct the entire unit, including optional network and ACL hardening.
    setup_root_path "$TEMPLATE_ROOT/$ROLE" directory && setup_root_path "$TEMPLATE_ROOT/$ROLE/$ROLE.service" file ||
        setup_die 'Unsafe service template.'
    if grep -Fxq 'Wants=network-online.target' "$META/unit.service"; then network=remote; fi
    if grep -Fxq 'LimitCORE=0' "$META/unit.service"; then acl_hardening=yes; fi
    setup_render_service "$TEMPLATE_ROOT/$ROLE/$ROLE.service" "$bind" "$key" "$network" |
        cmp -s - "$META/unit.service" || setup_die 'Saved service does not match the requested instance.'
}

setup_purge_quiet() {
    local listeners cwd fd dir=$INSTANCE
    setup_unit_state
    setup_no_unit
    setup_stopped && setup_empty_cgroup "$CONTROL_GROUP" || setup_die 'Cannot verify service shutdown.'
    if setup_exists "$UNIT" || setup_exists "/run/$NAME"; then setup_die 'Unit or runtime path remains.'; fi
    listeners=$(ss -H -ltn "sport = :$PORT") || setup_die 'Cannot verify listener state.'
    [[ -z $listeners ]] || setup_die 'Port is still in use.'
    for cwd in /proc/[0-9]*/cwd; do
        [[ ! $cwd -ef $INSTANCE && ! $cwd -ef $staged ]] || setup_die 'Instance directory is still in use.'
    done
    if setup_exists "$staged"; then dir=$staged; fi
    if setup_exists "$dir"; then
        setup_service_path "$dir" directory || setup_die 'Unsafe purge directory.'
    fi
    for fd in /proc/[0-9]*/fd/*; do
        [[ ! $fd -ef $LOG && ! $fd -ef $dir/$NAME.conf && ! $fd -ef $dir/$snapshot ]] ||
            setup_die 'An instance file is still open.'
    done
}

# The private marker records identities, never deletion paths. Rename the
# directory under root-only metadata before unlinking its individual files.
# The active log already has a protected parent and may be on another device.
setup_purge_finish() {
    local staged=$META/purge-data tmp path i record=$marker
    local -x TZ=UTC0
    local -a ids files
    setup_purge_paths
    setup_purge_quiet
    if setup_exists "$marker.done"; then
        if setup_exists "$marker" || setup_exists "$INSTANCE" || setup_exists "$LOG"; then
            setup_die 'Unexpected state during purge finalization.'
        fi
        record=$marker.done
    elif ! setup_exists "$marker"; then
        setup_purge_identity
        tmp=$(mktemp -- "$META_ROOT/.purge.XXXXXXXX") || setup_die 'Cannot stage purge.'
        {
            printf '%s\n' "$NAME"
            stat -c '%d:%i:%w' -- "$INSTANCE" "$META"
            for path in "$CONFIG" "$INSTANCE/$snapshot" "$LOG" "$META/version" "$META/unit.service"; do
                if [[ $path == "$INSTANCE/" ]] || ! setup_exists "$path"; then printf '%s\n' absent
                else stat -c '%d:%i:%z' -- "$path"; fi
            done
        } > "$tmp"
        setup_publish "$tmp" "$marker"
    fi
    setup_purge_file "$record" root
    mapfile -t ids < "$record"
    [[ ${#ids[@]} == 8 && ${ids[0]} == "$NAME" ]] || setup_die 'Invalid purge marker.'
    for i in 1 2 3 4 5 6 7; do
        if [[ ( $i == 4 || $i == 5 ) && ${ids[i]} == absent ]]; then continue; fi
        [[ ${ids[i]} =~ ^[0-9]+:[0-9]+:.+ ]] || setup_die 'Invalid purge identity.'
    done
    if [[ $record == "$marker" ]] || setup_exists "$META"; then
        [[ $(stat -c '%d:%i:%w' -- "$META") == "${ids[2]}" ]] || setup_die 'Purge metadata changed.'
    fi
    setup_purge_contents "$META" version unit.service purge-data || exit 1
    if setup_exists "$INSTANCE"; then
        ! setup_exists "$staged" && setup_service_path "$INSTANCE" directory &&
            [[ $(stat -c '%d:%i:%w' -- "$INSTANCE") == "${ids[1]}" ]] ||
            setup_die 'Instance changed during purge.'
        setup_publish "$INSTANCE" "$staged"
    fi
    if [[ $record == "$marker" ]] || setup_exists "$staged"; then
        setup_service_path "$staged" directory && [[ $(stat -c '%d:%i:%w' -- "$staged") == "${ids[1]}" ]] ||
            setup_die 'Invalid staged instance.'
        setup_purge_contents "$staged" "$NAME.conf" "$snapshot" || exit 1
    fi
    files=("$staged/$NAME.conf" "$staged/$snapshot" "$LOG" "$META/version" "$META/unit.service")
    setup_purge_quiet
    for i in 0 1 2 3 4; do
        path=${files[i]}
        if [[ $path == "$staged/" ]]; then continue; fi
        if ! setup_exists "$path"; then
            [[ $record != "$marker" || $i -lt 3 ]] || setup_die 'Missing ownership evidence.'
            continue
        fi
        [[ $record == "$marker" || $i -ge 3 ]] || setup_die 'State reappeared during finalization.'
        if (( i < 3 )); then setup_purge_file "$path" service
        else setup_purge_file "$path" root; fi
        [[ $(stat -c '%d:%i:%z' -- "$path") == "${ids[i+3]}" ]] ||
            setup_die "File changed during purge: $path."
    done
    if [[ $record == "$marker" ]]; then
        for i in 0 1 2; do
            path=${files[i]}
            if [[ $path != "$staged/" ]] && setup_exists "$path"; then
                [[ $(stat -c '%d:%i:%z' -- "$path") == "${ids[i+3]}" ]] || setup_die 'Purge target changed.'
                rm -- "$path" || setup_die 'Could not remove instance file.'
            fi
        done
        setup_publish "$marker" "$marker.done"
    fi
    if setup_exists "$staged"; then rmdir -- "$staged" || setup_die 'Staged directory is not empty.'; fi
    setup_purge_quiet
    if setup_exists "$INSTANCE" || setup_exists "$LOG"; then setup_die 'Instance state reappeared.'; fi
    if setup_exists "$META"; then
        rm -f -- "$META/version" "$META/unit.service" && rmdir -- "$META" ||
            setup_die 'Could not finish metadata removal.'
    fi
    rm -- "$marker.done" || setup_die 'Could not clear purge marker.'
    trap - EXIT
    printf '%s was permanently removed. Ready for fresh installation.\n' "$NAME"
}

setup_uninstall() {
    local purging=no snapshot=''
    [[ $1 == redis || $1 == sentinel ]] || setup_die 'Invalid service role.'
    setup_init "$1"
    shift
    if [[ $# == 2 && $2 == --purge ]]; then purging=yes
    elif (( $# != 1 )); then setup_die 'Expected PORT [--purge].'; fi
    setup_paths "$1"
    local marker=$META_ROOT/.purge-$NAME
    setup_lock
    if ! setup_exists "$STATE_ROOT"; then
        setup_die 'No managed instance found. Existing service and state were preserved.'
    fi
    setup_root_path "$STATE_ROOT" directory && setup_root_path "$UNIT_ROOT" directory ||
        setup_die 'Unsafe lifecycle parent directory.'
    if ! setup_exists "$META_ROOT" || { ! setup_exists "$META" && ! setup_exists "$marker" && ! setup_exists "$marker.done"; }; then
        setup_die 'No managed instance found. Existing service and state were preserved.'
    fi
    if [[ $purging == yes ]]; then
        if [[ $ROLE == redis ]]; then
            snapshot=dump_$PORT.rdb
            printf 'WARNING: Permanently deleting %s configuration, credentials, persistent data and active log.\n' "$NAME" >&2
        else
            printf 'WARNING: Permanently deleting %s monitoring state, configuration, credentials and active log.\n' "$NAME" >&2
        fi
        trap 'printf "Purge of %s incomplete. Resolve the error and retry: sudo sh ./scripts/uninstall-%s.sh %s --purge\n" "$NAME" "$ROLE" "$PORT" >&2' EXIT
        setup_purge_paths
        setup_service_account retained
        if setup_exists "$marker" || setup_exists "$marker.done"; then
            setup_purge_finish
            return
        fi
        setup_version
        setup_purge_identity
    else
        setup_metadata
    fi
    setup_unit_state
    if ! setup_exists "$UNIT"; then
        if [[ $FRAGMENT == "$UNIT" && -z $DROP_INS ]] && setup_stopped; then
            setup_empty_cgroup "$CONTROL_GROUP" || setup_die 'Removed unit still has active processes.'
            setup_forget_failure
            systemctl daemon-reload || setup_die 'Cannot reload systemd after prior unit removal.'
            setup_unit_state
        fi
        setup_no_unit
        rm -f -- "$META/pending-start"
        if [[ $purging == yes ]]; then setup_purge_finish; return; fi
        printf '%s is already uninstalled. Instance state was retained.\n' "$NAME"
        return
    fi
    setup_owned_unit
    if [[ $purging == yes ]]; then
        case "$UNIT_FILE_STATE" in
            disabled|enabled|enabled-runtime) ;;
            *) setup_die 'Unexpected systemd registration state.' ;;
        esac
    fi
    local prior_cgroup=$CONTROL_GROUP
    if [[ $purging == yes && $ACTIVE_STATE == failed ]]; then setup_forget_failure; fi
    systemctl stop -- "$NAME.service" >/dev/null 2>&1 ||
        setup_die 'Could not stop the service. Unit and state were retained.'
    setup_unit_state
    setup_owned_unit
    setup_stopped && setup_empty_cgroup "$CONTROL_GROUP" && setup_empty_cgroup "$prior_cgroup" ||
        setup_die 'Service still has an active state or processes.'
    if [[ $purging == yes ]]; then
        [[ $ACTIVE_STATE == inactive && $RESULT == success ]] || setup_die 'Service did not stop cleanly.'
    fi
    setup_forget_failure
    case "$UNIT_FILE_STATE" in
        enabled|enabled-runtime|linked|linked-runtime)
            systemctl disable -- "$NAME.service" >/dev/null 2>&1 || setup_die 'Could not remove boot enablement.' ;;
    esac
    rm -- "$UNIT"
    systemctl daemon-reload || setup_die 'Unit was removed, but systemd reload failed. Instance state was retained.'
    rm -f -- "$META/pending-start"
    if [[ $purging == yes ]]; then setup_purge_finish; return; fi
    printf '%s was uninstalled. Instance state was retained.\n' "$NAME"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    setup_install redis "$@"
fi
