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
[ -d "$source_dir" ] && [ ! -L "$source_dir" ] &&
    [ "$(pwd -P)" = "$source_dir" ] || die 'Run from the real $HOME/InstallScripts directory.'
[ -d scripts ] && [ -d templates ] || die 'Missing scripts or templates.'
links=$(find scripts templates -type l -print -quit)
[ -z "$links" ] || die 'Remove symbolic links from scripts and templates.'

# Only publish the runtime release files. The preparation helper stays local.
set -- scripts/build.sh scripts/optimize_os.sh scripts/test-ha.sh \
    scripts/gen-redis-settings.sh scripts/gen-sentinel-settings.sh \
    scripts/install-redis.sh scripts/install-sentinel.sh \
    scripts/uninstall-redis.sh scripts/uninstall-sentinel.sh \
    templates/redis/redis_v5.conf templates/redis/redis_v6.conf \
    templates/redis/redis_v7.conf templates/redis/redis_v8.conf \
    templates/redis/redis.service templates/sentinel/sentinel.conf \
    templates/sentinel/sentinel.service templates/logrotate/logrotate.conf
for file do
    [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || die "Unsafe or missing input: $file"
done

unsafe=$(find / /opt -maxdepth 0 ! -type d -o ! -uid 0 -o -perm /022)
[ -z "$unsafe" ] && [ -x /opt ] || die 'Require protected root-owned / and /opt directories.'
# Serialize preparations without creating a lock file or changing the lifecycle lock.
exec 9</opt
flock -n -x 9 || die 'Another preparation is active or /opt cannot be locked.'
[ ! -L "$dest" ] && { [ ! -e "$dest" ] || [ -d "$dest" ]; } || die "Unsafe destination: $dest"
awk -v dest="$dest" '$5 == dest || index($5, dest "/") == 1 { exit 1 }' /proc/self/mountinfo ||
    die 'Cannot safely replace a mounted installation tree.'

old_id=''
if [ -d "$dest" ]; then old_id=$(stat -c '%d:%i' "$dest"); fi
slot=$(sudo mktemp -d /opt/InstallScripts.backup.XXXXXXXX)
printf 'Staging directory: %s\n' "$slot" >&2
[ "$(stat -c '%u:%a' "$slot")" = 0:700 ] || die 'Expected a root-private staging directory.'
new=$slot/new
previous=$slot/previous

# A no-clobber move can silently skip. Check directory identity after each move.
identity() { sudo stat -c '%d:%i' -- "$1"; }
absent() { [ -x /opt ] && [ ! -e "$dest" ] && [ ! -L "$dest" ]; }
recover() {
    trap - EXIT HUP INT TERM
    if [ -n "$old_id" ] && absent && [ "$(identity "$previous")" = "$old_id" ] &&
        sudo mv -Tn "$previous" "$dest" && [ "$(identity "$dest")" = "$old_id" ]; then
        printf 'Restored previous installation scripts.\n' >&2
    fi
    die "Preparation interrupted or failed. Keep operations paused and inspect $slot and $dest."
}
trap recover EXIT
trap 'exit 1' HUP INT TERM

sudo install -d -o root -g root -m 0755 "$new" "$new/scripts" "$new/templates" \
    "$new/templates/redis" "$new/templates/sentinel" "$new/templates/logrotate"
for file do
    # Open each input as the login user, never by privileged pathname lookup.
    sudo install -T -o root -g root -m 0644 /dev/stdin "$new/$file" < "$file"
    sudo cmp - "$new/$file" < "$file"
done
unsafe=$(sudo find "$new" ! -uid 0 -o ! -gid 0 -o \
    ! \( -type d -perm 0755 -o -type f -perm 0644 \))
[ -z "$unsafe" ] || die 'Unsafe staged ownership, permissions or file type.'
new_id=$(identity "$new")
if [ -n "$old_id" ]; then
    [ "$(identity "$dest")" = "$old_id" ] || die 'Destination changed during preparation.'
    printf 'Backup: %s\n' "$previous" >&2
    sudo mv -Tn "$dest" "$previous"
    absent && [ "$(identity "$previous")" = "$old_id" ] || die 'Backup move failed.'
fi
sudo mv -Tn "$new" "$dest"
[ "$(identity "$dest")" = "$new_id" ] || die 'Replacement failed.'
trap - EXIT HUP INT TERM
if [ -z "$old_id" ]; then sudo rmdir "$slot"; fi
printf 'Ready: %s\n' "$dest"
