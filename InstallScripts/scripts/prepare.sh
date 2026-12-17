#!/bin/sh
# Run from the private, reviewed release. Only system utilities run as root.
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077

die() { printf 'prepare: %s\n' "$*" >&2; exit 1; }
[ "$#" -eq 0 ] || die 'Usage: sh ./scripts/prepare.sh'
[ "$(id -u)" -ne 0 ] || die 'Run as your normal login user.'

source_dir=$HOME/InstallScripts
dest=/opt/InstallScripts
state=$dest.backup
previous=$state/previous
pending=$state/pending
new=$pending/new
rollback=$pending/rollback
expired=$pending/expired
[ -d "$source_dir" ] && [ ! -L "$source_dir" ] &&
    [ "$(pwd -P)" = "$source_dir" ] || die 'Run from the real $HOME/InstallScripts directory.'
[ -d scripts ] && [ -d templates ] || die 'Missing scripts or templates.'
links=$(find scripts templates -type l -print -quit)
[ -z "$links" ] || die 'Remove symbolic links from scripts and templates.'

# Only publish the runtime release files. The preparation helper stays local.
set -- scripts/build.sh scripts/optimize_os.sh \
    scripts/gen-redis-settings.sh scripts/gen-sentinel-settings.sh \
    scripts/install-redis.sh scripts/install-sentinel.sh \
    scripts/uninstall-redis.sh scripts/uninstall-sentinel.sh \
    templates/redis/redis_v5.conf templates/redis/redis_v6.conf \
    templates/redis/redis_v7_v8.conf \
    templates/redis/redis.service templates/sentinel/sentinel.conf \
    templates/sentinel/sentinel.service templates/logrotate/logrotate.conf
for file do
    [ -f "$file" ] && [ -s "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || die "Unsafe or missing input: $file"
done

unsafe=$(find / /opt -maxdepth 0 ! -type d -o ! -uid 0 -o -perm /022)
[ -z "$unsafe" ] && [ -x /opt ] || die 'Require protected root-owned / and /opt directories.'
# Serialize preparations without creating a lock file or changing the lifecycle lock.
exec 9</opt
flock -n -x 9 || die 'Another preparation is active or /opt cannot be locked.'
[ ! -L "$dest" ] && { [ ! -e "$dest" ] || [ -d "$dest" ]; } || die "Unsafe destination: $dest"
awk -v dest="$dest" -v state="$state" '
    $5 == dest || index($5, dest "/") == 1 ||
    $5 == state || index($5, state "/") == 1 { exit 1 }
' /proc/self/mountinfo ||
    die 'Cannot safely replace a mounted installation tree.'

# stat without -L rejects links. 41c0 is a directory with mode 0700.
private() { [ "$(sudo stat -c '%u:%g:%f' -- "$1")" = 0:0:41c0 ]; }
identity() { sudo stat -c '%d:%i' -- "$1"; }
absent() { [ -x /opt ] && [ ! -e "$dest" ] && [ ! -L "$dest" ]; }
move_tree() {
    sudo mv -Tn -- "$1" "$2" && [ "$(identity "$2")" = "$3" ]
}
# Require every release path, without rejecting additional generated output.
valid_release() {
    tree=$1
    shift
    bad=$(sudo find "$tree" "$tree/scripts" "$tree/templates" "$tree/templates/redis" \
        "$tree/templates/sentinel" "$tree/templates/logrotate" -maxdepth 0 \
        ! \( -type d -uid 0 -gid 0 -perm 0755 \) -print) || return 1
    [ -z "$bad" ] || return 1
    for file do set -- "$@" "$tree/$file"; shift; done
    bad=$(sudo find "$@" -maxdepth 0 \
        ! \( -type f -uid 0 -gid 0 -perm 0644 -size +0c -links 1 \) -print) || return 1
    [ -z "$bad" ]
}
old_id=''
if [ -d "$dest" ]; then
    [ "$(stat -c '%u:%g:%a' "$dest")" = 0:0:755 ] || die 'Unsafe deployed directory.'
    old_id=$(identity "$dest")
else
    # A pre-retention helper may have stopped between its two renames.
    legacy=$(sudo find /opt -maxdepth 1 -name 'InstallScripts.backup.????????' -print -quit)
    [ -z "$legacy" ] || die "Missing deployment. Inspect $legacy before preparing."
fi
if [ ! -e "$state" ] && [ ! -L "$state" ]; then
    sudo mkdir -m 0700 "$state" "$state/managed-v1"
fi
private "$state" && private "$state/managed-v1" || die "Unrecognized backup directory: $state"
unexpected=$(sudo find "$state" -mindepth 1 -maxdepth 1 ! -name managed-v1 ! -name previous -print -quit)
[ -z "$unexpected" ] || die "Keep operations paused. Inspect unresolved state: $unexpected"
prior_id=$(sudo find "$state" -mindepth 1 -maxdepth 1 -name previous -printf '%D:%i')
if [ -n "$prior_id" ]; then
    [ -n "$old_id" ] && [ "$(sudo stat -c '%u:%g:%f' "$previous")" = 0:0:41ed ] ||
        die "Missing deployment or unsafe backup. Inspect $previous."
    valid_release "$dest" "$@" || die "Unsafe or incomplete deployment. Preserve $previous and inspect $dest."
fi

# Remove only named release files and empty directories. Extra contents stay private.
remove_release() {
    tree=$1
    shift
    for file do set -- "$@" "$tree/$file"; shift; done
    sudo rm -f -- "$@" &&
        sudo rmdir "$tree/scripts" "$tree/templates/redis" "$tree/templates/sentinel" \
            "$tree/templates/logrotate" "$tree/templates" "$tree"
}
new_id=''
unchanged() {
    if [ -z "$old_id" ]; then absent
    else [ "$(identity "$dest")" = "$old_id" ]; fi
}
recover() {
    trap - EXIT HUP INT TERM
    if [ -n "$old_id" ] && absent && [ "$(identity "$rollback")" = "$old_id" ] &&
        move_tree "$rollback" "$dest" "$old_id"; then
        printf 'Restored previous installation scripts.\n' >&2
    fi
    # Never clean after publication. In particular, exchange puts the old tree at new.
    if unchanged; then
        if [ -n "$new_id" ] && [ "$(identity "$new")" = "$new_id" ]; then
            remove_release "$new" "$@" || :
        fi
        sudo rmdir "$pending" || :
    fi
    die "Preparation interrupted or failed. Keep operations paused and inspect $state and $dest."
}
sudo mkdir -m 0700 "$pending"
trap 'recover "$@"' EXIT
trap 'exit 1' HUP INT TERM
printf 'Staging directory: %s\n' "$pending" >&2
sudo mkdir -m 0755 "$new"
new_id=$(identity "$new")
sudo install -d -o root -g root -m 0755 "$new/scripts" "$new/templates" \
    "$new/templates/redis" "$new/templates/sentinel" "$new/templates/logrotate"
for file do
    # Open each input as the login user, never by privileged pathname lookup.
    sudo install -T -o root -g root -m 0644 /dev/stdin "$new/$file" < "$file"
    sudo cmp - "$new/$file" < "$file"
done
valid_release "$new" "$@" || die 'Unsafe or incomplete staged release.'
[ "$(identity "$new")" = "$new_id" ] || die 'Staging directory changed.'
if [ -z "$old_id" ]; then
    move_tree "$new" "$dest" "$new_id" || die 'Publication failed.'
else
    [ "$(identity "$dest")" = "$old_id" ] || die 'Destination changed during preparation.'
    if mv --help | grep -q -- '--exchange' && sudo mv --exchange --no-copy -T "$new" "$dest"; then
        rollback=$new
    else
        # Some filesystems only support ordinary renames.
        unchanged && [ "$(identity "$new")" = "$new_id" ] || die 'Cannot safely retry publication.'
        move_tree "$dest" "$rollback" "$old_id" && absent || die 'Backup move failed.'
        move_tree "$new" "$dest" "$new_id" || die 'Replacement failed.'
    fi
    [ "$(identity "$dest")" = "$new_id" ] && [ "$(identity "$rollback")" = "$old_id" ] ||
        die 'Replacement failed.'
    if [ -n "$prior_id" ]; then
        move_tree "$previous" "$expired" "$prior_id" || die 'Backup rotation failed.'
    fi
    move_tree "$rollback" "$previous" "$old_id" || die 'Cannot retain previous deployment.'
    printf 'Backup: %s\n' "$previous" >&2
fi
if [ -n "$prior_id" ]; then
    # Never expire local additions, generated credentials or unusual file types.
    # Count the six directories as well as the allowlisted files.
    entries=$(sudo find "$expired" -xdev -printf x)
    if [ "${#entries}" -eq "$(( $# + 6 ))" ] && valid_release "$expired" "$@"; then
        remove_release "$expired" "$@"
    else
        archive=$(sudo mktemp -d /opt/InstallScripts.backup.XXXXXXXX)
        move_tree "$expired" "$archive/previous" "$prior_id" || die 'Cannot preserve exceptional backup.'
        printf 'Preserved nonstandard backup: %s/previous\n' "$archive" >&2
    fi
fi
sudo rmdir "$pending"
trap - EXIT HUP INT TERM
printf 'Ready: %s\n' "$dest"
