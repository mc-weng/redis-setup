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

run
grep -Fx "Ready: $dest" "$HOME/out"
check_tree
sudo touch "$dest/stale" "$dest/scripts/test-ha.sh" "$dest/templates/redis/redis_v7.conf" "$dest/templates/redis/redis_v8.conf"
sudo mkdir "$dest/generated"
sudo touch "$dest/generated/private"
echo '# refresh' >> scripts/optimize_os.sh
run
first=$(backup)
[[ $first == "$dest".backup.????????/previous && $(stat -c %a "${first%/*}") == 700 ]]
sudo test -f "$first/stale"
[[ ! -e $dest/scripts/test-ha.sh && ! -e $dest/templates/redis/redis_v7.conf && ! -e $dest/templates/redis/redis_v8.conf ]]
sudo test -f "$first/generated/private"
check_tree
run
second=$(backup)
[[ $second != "$first" ]]
sudo test -d "$second"
sudo test -f "$first/stale"
[[ ! -e $dest/scripts/test-ha.sh && ! -e $dest/templates/redis/redis_v7.conf && ! -e $dest/templates/redis/redis_v8.conf ]]
check_tree
echo 'PASS fresh, repeated refresh, private backups, exact files, permissions and bytes'

# Inject failures into the isolated copy at each directory move boundary.
original=$(stat -c %i "$dest")
fault() {
    sed "$1" "$HOME/original" > "$helper"
    reject
    grep -q 'Keep operations paused' "$HOME/log"
}
fault '/^    sudo cmp/i\    sudo truncate -s 0 "$new/$file"'
[[ $(stat -c %i "$dest") == "$original" ]]
fault '/^    sudo mv -Tn "$dest"/c\    :'
[[ $(stat -c %i "$dest") == "$original" ]]
for action in 'exit 1' 'kill -TERM $$' ':'; do
    fault "/^sudo mv -Tn/c\\$action"
    grep -q 'Restored previous' "$HOME/log"
    [[ $(stat -c %i "$dest") == "$original" ]]
done
fault '/^sudo mv -Tn/i\sudo ln -s /nonexistent "$dest"'
[[ -L $dest && $(backup) == "$dest".backup.????????/previous && $(sudo stat -c %i "$(backup)") == "$original" ]]
sudo unlink "$dest"
sudo mv -Tn "$(backup)" "$dest"
fault '/^sudo mv -Tn/a\kill -TERM $$'
[[ $(stat -c %i "$dest") != "$original" && $(sudo stat -c %i "$(backup)") == "$original" ]]
check_tree
[[ ! -e $HOME/built ]]
echo 'PASS staging failure, skipped moves, rollback, destination collision, signals and build isolation'
