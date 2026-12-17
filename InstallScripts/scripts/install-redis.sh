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
# are managed. The instance directory and log survive uninstall and failures.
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
    local output key value
    LOAD_STATE='' ACTIVE_STATE='' RESULT='' FRAGMENT='' DROP_INS='' UNIT_FILE_STATE='' MAIN_PID='' CONTROL_PID='' CONTROL_GROUP=''
    output=$(systemctl show --no-pager -p LoadState -p ActiveState -p FragmentPath \
        -p Result -p DropInPaths -p UnitFileState -p MainPID -p ControlPID -p ControlGroup -- "$NAME.service" 2>/dev/null) || :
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

setup_metadata() {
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
    if setup_exists "$META"; then
        retained=true
        setup_metadata
        cmp -s -- "$META/version" <(printf '%s\n' "$VERSION") ||
            setup_die 'Retained instance requires the same installed Redis version.'
        while (( $# )); do
            [[ $# -ge 2 && ( $MAJOR == 7 || $MAJOR == 8 ) ]] ||
                setup_die 'Use only PORT to reinstall a retained instance. Matching --maxmemory SIZE and --acl-prefix PREFIX are also accepted.'
            case $1 in
                --maxmemory)
                    [[ $ROLE == redis && -z $requested_memory ]] || setup_usage
                    requested_memory=$(setup_memory_bytes "$2") || exit 1 ;;
                --acl-prefix)
                    [[ -z $requested_prefix ]] || setup_die 'Specify --acl-prefix only once.'
                    setup_check_prefix "$2"
                    requested_prefix=$2 ;;
                *) setup_die 'Use only PORT to reinstall a retained instance. Matching --maxmemory SIZE and --acl-prefix PREFIX are also accepted.' ;;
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
        printf '%s was restored and remains stopped. Verify its data and role before starting.\n' "$NAME"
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

setup_uninstall() {
    setup_init "$1"
    shift
    (( $# == 1 )) || setup_die 'Expected PORT.'
    setup_paths "$1"
    setup_lock
    if ! setup_exists "$STATE_ROOT"; then
        setup_die 'No managed instance found. Existing service and state were preserved.'
    fi
    setup_root_path "$STATE_ROOT" directory && setup_root_path "$UNIT_ROOT" directory ||
        setup_die 'Unsafe lifecycle parent directory.'
    if ! setup_exists "$META_ROOT" || ! setup_exists "$META"; then
        setup_die 'No managed instance found. Existing service and state were preserved.'
    fi
    setup_metadata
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
        printf '%s is already uninstalled. Instance state was retained.\n' "$NAME"
        return
    fi
    setup_owned_unit
    local prior_cgroup=$CONTROL_GROUP
    systemctl stop -- "$NAME.service" >/dev/null 2>&1 ||
        setup_die 'Could not stop the service. Unit and state were retained.'
    setup_unit_state
    setup_owned_unit
    setup_stopped && setup_empty_cgroup "$CONTROL_GROUP" && setup_empty_cgroup "$prior_cgroup" ||
        setup_die 'Service still has an active state or processes.'
    setup_forget_failure
    case "$UNIT_FILE_STATE" in
        enabled|enabled-runtime|linked|linked-runtime)
            systemctl disable -- "$NAME.service" >/dev/null 2>&1 || setup_die 'Could not remove boot enablement.' ;;
    esac
    rm -- "$UNIT"
    systemctl daemon-reload || setup_die 'Unit was removed, but systemd reload failed. Instance state was retained.'
    rm -f -- "$META/pending-start"
    printf '%s was uninstalled. Instance state was retained.\n' "$NAME"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    setup_install redis "$@"
fi
