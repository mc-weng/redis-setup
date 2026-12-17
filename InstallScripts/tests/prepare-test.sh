#!/bin/bash
# Run as a login user with sudo on a disposable Debian/Ubuntu test host.
# Redirect the fixed /opt paths only in a temporary copy, never in production.
set -euo pipefail
[[ $EUID != 0 ]] || exit 1
project=$(cd -P "$(dirname "$0")/.." && pwd)
sudo -v
HOME=$(mktemp -d)
export HOME
trap 'rm -rf -- "$HOME"' EXIT
base=$(sudo mktemp -d /opt/prepare-test.XXXXXXXX)
[[ $base == /opt/prepare-test.???????? ]] || exit 1
trap 'cd /; sudo rm -rf -- "$base"; rm -rf -- "$HOME"' EXIT
sudo chmod 755 "$base"
sudo mkdir "$base/opt"
root=$base/opt
dest=$root/InstallScripts
mkdir "$HOME/InstallScripts"
cd "$HOME/InstallScripts"
cp -R "$project/scripts" "$project/templates" .
helper=scripts/prepare.sh
sed "s|/opt\\b|$root|g" "$project/$helper" > "$HOME/original"
cp "$HOME/original" "$helper"
# A build invocation must be visible even if it runs without privilege.
printf 'touch "%s/built"; exit 99\n' "$HOME" > scripts/build.sh
mkdir generated
touch generated/private.conf scripts/extra.sh templates/credentials scripts/error.log
expected=(scripts/{build,optimize_os}.sh scripts/gen-{redis,sentinel}-settings.sh
    scripts/{install,uninstall}-{redis,sentinel}.sh templates/redis/{redis_v{5,6,7_v8}.conf,redis.service}
    templates/sentinel/sentinel.{conf,service} templates/logrotate/logrotate.conf)

run() { sh "./$helper" "$@" > "$HOME/out" 2> "$HOME/log"; }
reject() {
    if run "$@"; then echo 'Unexpected preparation success' >&2; exit 1; fi
    [[ ! -s $HOME/out ]]
}
check_tree() {
    [[ $(find "$dest" -type f | wc -l) == 15 ]]
    [[ -z $(find "$dest" ! -uid 0 -o ! -gid 0 -o ! \( -type f -perm 0644 -o -type d -perm 0755 \)) ]]
    for file in "${expected[@]}"; do cmp "$file" "$dest/$file"; done
}
backup() { sed -n 's/^Backup: //p' "$HOME/log"; }

reject extra
# Exercise the root guard without executing a workspace script as root.
sed 's/$(id -u)/0/' "$HOME/original" > "$helper"
reject
grep -q 'normal login user' "$HOME/log"
cp "$HOME/original" "$helper"
(cd scripts; if sh prepare.sh 2>/dev/null; then exit 1; fi)
mv scripts/optimize_os.sh saved
reject
mkfifo scripts/optimize_os.sh
reject
rm scripts/optimize_os.sh
ln -s ../saved scripts/optimize_os.sh
reject
mv -T saved scripts/optimize_os.sh
mv templates/redis saved
ln -s ../saved templates/redis
reject
rm templates/redis
mv saved templates/redis
sudo chmod 777 "$root"
reject
sudo chmod 755 "$root"
sudo chown "$(id -u)" "$root"
reject
sudo chown root "$root"
sudo ln -s /nonexistent "$dest"
reject
sudo unlink "$dest"
sudo touch "$dest"
reject
sudo unlink "$dest"
( exec 8<"$root"; flock -x 8; reject; grep -q 'Another preparation' "$HOME/log" )
printf '1 2 3 / %s/subtree rw - tmpfs tmpfs rw\n' "$dest" > "$HOME/mounts"
sed 's|/proc/self/mountinfo|"$HOME/mounts"|' "$HOME/original" > "$helper"
reject
grep -q 'mounted installation' "$HOME/log"
cp "$HOME/original" "$helper"
echo 'PASS invocation, input types, links, parents, destination, lock and mount checks'

state=$dest.backup
previous=$state/previous
pending=$state/pending
inode() { sudo stat -c '%d:%i' "$1"; }
clean() { sudo test ! -e "$pending"; }
sudo ln -s /nonexistent "$state"
reject
sudo unlink "$state"
sudo mkdir -m 700 "$state"
reject
sudo rmdir "$state"
run
grep -Fx "Ready: $dest" "$HOME/out"
check_tree
clean
sudo test ! -e "$previous"
[[ $(stat -c %a "$state") == 700 ]]
first=$(inode "$dest")
echo '# B' >> scripts/optimize_os.sh
run
[[ $(backup) == "$previous" && $(inode "$previous") == "$first" ]]
check_tree
for revision in C D E; do
    last=$(inode "$dest")
    cp scripts/optimize_os.sh "$HOME/last"
    echo "# $revision" >> scripts/optimize_os.sh
    run
    check_tree
    clean
    [[ $(inode "$previous") == "$last" ]]
    sudo cmp "$HOME/last" "$previous/scripts/optimize_os.sh"
    [[ $(sudo find "$root" -name 'InstallScripts.backup*' -printf x) == x ]]
done
echo 'PASS fresh and repeated publication, exact files, permissions and one preceding release'

# A legacy slot and non-release contents must survive rotation.
legacy=$dest.backup.ABCDEFGH
sudo mkdir -m 700 "$legacy"
sudo touch "$legacy/keep" "$dest/stale" "$dest/scripts/test-ha.sh" "$dest/templates/redis/redis_v7.conf"
sudo mkdir "$dest/generated"
sudo touch "$dest/generated/private"
sudo ln -s "$HOME/last" "$dest/foreign"
run
sudo test -f "$previous/stale"
check_tree
run
archive=$(sed -n 's/^Preserved nonstandard backup: //p' "$HOME/log")
[[ $archive == "$dest".backup.????????/previous ]]
sudo test -f "$archive/generated/private"
sudo test -L "$archive/foreign"
sudo test -f "$legacy/keep"
check_tree
echo 'PASS legacy, generated and unrelated contents preserved outside rotation'

original=$(inode "$dest")
prior=$(inode "$previous")
unchanged() {
    [[ $(inode "$dest") == "$original" && $(inode "$previous") == "$prior" ]]
    clean
}
chmod 000 scripts/install-redis.sh
reject
chmod 644 scripts/install-redis.sh
unchanged
sudo mv "$dest/scripts/install-redis.sh" "$legacy/original"
reject
sudo ln -s "$legacy/original" "$dest/scripts/install-redis.sh"
reject
sudo unlink "$dest/scripts/install-redis.sh"
sudo mv "$legacy/original" "$dest/scripts/install-redis.sh"
unchanged
sudo chmod 777 "$state"
reject
sudo chmod 700 "$state"
sudo mv "$previous" "$legacy/safe"
sudo ln -s "$legacy/safe" "$previous"
reject
sudo unlink "$previous"
sudo mv "$legacy/safe" "$previous"
unchanged
printf '1 2 3 / %s/scripts rw - tmpfs tmpfs rw\n' "$previous" > "$HOME/mounts"
sed 's|/proc/self/mountinfo|"$HOME/mounts"|' "$HOME/original" > "$helper"
reject
unchanged
echo 'PASS unreadable source, damaged deployment, unsafe state, symlink backup and nested backup mount rejection'

# Force the portable path even on hosts with coreutils exchange.
sed '/if mv --help/c\    if false; then' "$HOME/original" > "$HOME/portable"
fault() {
    sed "$1" "${2:-$HOME/portable}" > "$helper"
    reject
    grep -q 'Keep operations paused' "$HOME/log"
}
fault '/^sudo mkdir -m 0755/c\    exit 1'
unchanged
fault '/^sudo install -d/i\sudo mkdir "$new/scripts"; exit 1'
unchanged
fault '/^    sudo cmp/i\    sudo truncate -s 0 "$new/$file"'
unchanged
fault '/^    sudo install -T/c\    cat "$file" > /dev/full'
grep -q 'No space left' "$HOME/log"
unchanged
fault '/^        move_tree "$dest"/c\        exit 1'
unchanged
for action in 'exit 1' 'kill -TERM $$' ':'; do
    fault "/^        move_tree \"\$new\" \"\$dest\"/c\\        $action"
    grep -q 'Restored previous' "$HOME/log"
    unchanged
done
echo 'PASS staged corruption, ENOSPC, failed publication and TERM rollback'

# Simulate a collision, then SIGKILL in the two-move gap. Recovery is manual.
for action in 'sudo ln -s /nonexistent "$dest"' 'kill -KILL $$'; do
    sed "/^        move_tree \"\$new\" \"\$dest\"/c\\        $action" "$HOME/portable" > "$helper"
    reject
    [[ $(inode "$pending/rollback") == "$original" && $(inode "$previous") == "$prior" ]]
    if [[ -L $dest ]]; then sudo unlink "$dest"; fi
    cp "$HOME/original" "$helper"
    reject
    sudo mv -T "$pending/rollback" "$dest"
    sudo mv -T "$pending" "$legacy/recovered-$RANDOM"
    unchanged
done
echo 'PASS collision and hard interruption preserve both deployments and block retry'

# After publication the original live tree must survive, including after exchange.
fault '/^    if \[ -n "$prior_id" \]; then/i\    kill -TERM $$' "$HOME/original"
old=$pending/rollback
if sudo test ! -d "$old"; then old=$pending/new; fi
[[ $(inode "$old") == "$original" && $(inode "$previous") == "$prior" ]]
check_tree
cp "$HOME/original" "$helper"
reject
sudo mv -T "$pending" "$legacy/after-publish"
original=$(inode "$dest")
fault '/^    move_tree "$rollback" "$previous"/c\    exit 1'
[[ $(inode "$pending/expired") == "$prior" && $(inode "$pending/rollback") == "$original" ]]
check_tree
sudo mv -T "$pending/rollback" "$previous"
sudo mv -T "$pending" "$legacy/rotation"
prior=$(inode "$previous")
original=$(inode "$dest")
fault '/^        remove_release "$expired"/c\        exit 1'
[[ $(inode "$pending/expired") == "$prior" && $(inode "$previous") == "$original" ]]
cp "$HOME/original" "$helper"
reject
check_tree
[[ ! -e $HOME/built ]]
echo 'PASS post-publication interruption, rotation failure, cleanup failure and build isolation'
