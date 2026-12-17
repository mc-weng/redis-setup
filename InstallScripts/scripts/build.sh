#!/bin/sh
set -eu
umask 077
export LC_ALL=C

die() { printf '%s\n' "$*" >&2; exit 1; }

usage='Usage: build.sh MAJOR.MINOR.PATCH [--skip-tests]
Run as a normal user. Both upstream suites must pass by default.
--skip-tests skips Redis and Sentinel tests. New binaries will be unqualified.'
tests=passed
case $# in
    1) if [ "$1" = --help ]; then printf '%s\n' "$usage"; exit 0; fi ;;
    2) [ "$2" = --skip-tests ] || die "$usage"; tests=skipped ;;
    *) die "$usage" ;;
esac
version=$1
case "$version" in ''|*[!0-9.]*) die 'Invalid Redis version' ;; esac
printf '%s\n' "$version" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' ||
    die 'Expected an exact MAJOR.MINOR.PATCH Redis release'

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
major=${version%%.*}
template_major=$major
case $major in 7|8) template_major=7_v8 ;; esac
template="$script_dir/../templates/redis/redis_v$template_major.conf"
[ -f "$template" ] && [ -r "$template" ] ||
    die "Redis $major is unsupported: missing redis_v$template_major.conf"
[ "$(id -u)" -ne 0 ] || die 'Run build.sh as a normal user. Only binary publication uses sudo.'

bin=/usr/local/bin
receipt="$bin/.redis-setup-version"
programs='redis-server redis-cli redis-benchmark'
aliases='redis-sentinel redis-check-rdb redis-check-aof'

trusted_path() {
    [ ! -L "$1" ] && [ "$(stat -c %u -- "$1")" = 0 ] || return 1
    case "$(stat -c %a -- "$1")" in
        *[2367]?|*[2367]) return 1 ;;
        [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) return 0 ;;
        *) return 1 ;;
    esac
}

verify_version() {
    server_info=$("$1/redis-server" --version) &&
    client_info=$("$1/redis-cli" --version) &&
    printf '%s\n' "$server_info" | awk -v version="$version" '
        $1 == "Redis" && $2 == "server" && $3 == "v=" version { matched = 1 }
        END { exit !matched }
    ' &&
    [ "$client_info" = "redis-cli $version" ]
}

for directory in / /usr /usr/local "$bin"; do
    [ -d "$directory" ] && trusted_path "$directory" ||
        die "Expected a protected root-owned directory: $directory"
done
previous=''
if [ -e "$receipt" ] || [ -L "$receipt" ]; then
    [ -f "$receipt" ] && trusted_path "$receipt" || die 'Unsafe Redis build receipt.'
    # Detect any replacement or metadata change while a tested rebuild runs.
    previous=$(cd "$bin" && TZ=UTC0 stat -c '%d:%i:%f:%u:%g:%z' .redis-setup-version $programs $aliases)
    for program in $programs; do
        [ -f "$bin/$program" ] && trusted_path "$bin/$program" && [ -x "$bin/$program" ] ||
            die "Incomplete Redis installation: $bin/$program"
    done
    for alias in $aliases; do
        [ "$(stat -c %u -- "$bin/$alias")" = 0 ] &&
            [ "$(readlink -- "$bin/$alias")" = redis-server ] &&
            [ "$bin/$alias" -ef "$bin/redis-server" ] ||
            die "Unexpected Redis link: $bin/$alias"
    done
    header=$(head -n 1 -- "$receipt")
    case "$header" in
        "$version") status=unknown
            printf '%s\n' "$version" | cmp -s - "$receipt" ||
                printf '%s' "$version" | cmp -s - "$receipt" || die 'Invalid Redis build receipt.' ;;
        "$version passed"|"$version skipped")
            status=${header#* }
            hashes=$(cd "$bin" && sha256sum $programs)
            printf '%s\n%s\n' "$header" "$hashes" | cmp -s - "$receipt" ||
                die 'Redis binaries differ from the publication record.' ;;
        *) die 'Existing Redis installation or incomplete publication. Inspect it before retrying; upgrades are separate.' ;;
    esac
    verify_version "$bin" || die 'Installed Redis version does not match the publication record'
    if [ "$status" = passed ]; then
        printf 'Reusing Redis %s in %s. Both upstream suites passed previously.\n' "$version" "$bin"
        exit 0
    fi
    if [ "$tests" = skipped ]; then
        printf 'WARNING: Reusing Redis %s with --skip-tests. Upstream qualification: %s.\n' "$version" "$status" >&2
        exit 0
    fi
    printf 'Redis %s qualification: %s. Rebuilding with both upstream suites.\n' "$version" "$status"
else
    for name in $programs $aliases; do
        if [ -e "$bin/$name" ] || [ -L "$bin/$name" ]; then
            die "Existing $bin/$name would be replaced. Redis upgrades are separate."
        fi
    done
fi

if [ "$tests" = skipped ]; then
    printf '%s\n' 'WARNING: Upstream Redis and Sentinel tests will be skipped.' \
        'The resulting binaries will not have passed local upstream qualification.' >&2
fi

work=$(mktemp -d /tmp/redis-build.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
cd -- "$work"
archive="redis-$version.tar.gz"
wget -e check_certificate=on --max-redirect=0 --output-document="$archive" \
    "https://download.redis.io/releases/$archive"
wget -q -e check_certificate=on --max-redirect=0 -O hashes \
    https://raw.githubusercontent.com/redis/redis-hashes/master/README ||
    die 'Cannot download the Redis SHA-256 manifest.'
digest=$(awk -v archive="$archive" '$1 == "hash" && $2 == archive && $3 == "sha256" {print $4}' hashes)
case "$digest" in ''|*[!0-9a-f]*) die 'Missing or ambiguous Redis SHA-256 digest.' ;; esac
[ "${#digest}" = 64 ] && printf '%s  %s\n' "$digest" "$archive" | sha256sum -c - ||
    die 'Redis archive integrity check failed.'
tar -xzf "$archive"
cd -- "redis-$version"
# Keep parallel builds, but never inherit dry-run or ignore-error make options.
unset MAKEFILES GNUMAKEFLAGS MFLAGS
if ! printf '%s' "${MAKEFLAGS:-}" | grep -zEq '^(-j *|--jobs=)[0-9]+$'; then
    unset MAKEFLAGS
fi
make -C src all
compiled=$(cd src && sha256sum $programs)
if [ "$tests" = passed ]; then
    make -C src test
    make -C src test-sentinel
fi
verify_version "$PWD/src" || die 'Built Redis version does not match the requested release'

sudo -- /bin/sh -s -- "$PWD/src" "$version" "$tests" "$previous" "$compiled" <<'PUBLISH'
set -eu
umask 077
source_dir=$1
version=$2
tests=$3
previous=$4
compiled=$5
bin=/usr/local/bin
receipt="$bin/.redis-setup-version"
programs='redis-server redis-cli redis-benchmark'
aliases='redis-sentinel redis-check-rdb redis-check-aof'

exec 9>/run/redis-setup.lock
flock -x 9
for directory in / /usr /usr/local "$bin"; do
    [ -d "$directory" ] && [ ! -L "$directory" ] && [ "$(stat -c %u -- "$directory")" = 0 ] ||
        { printf 'Unsafe Redis destination: %s\n' "$directory" >&2; exit 1; }
    mode=$(stat -c %a -- "$directory")
    case "$mode" in
        *[2367]?|*[2367]) printf 'Writable Redis destination: %s\n' "$directory" >&2; exit 1 ;;
    esac
done
stage=$(mktemp -d "$bin/.redis-publish.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
for program in $programs; do
    install -m 0755 -T -- "$source_dir/$program" "$stage/$program"
    cmp -s -- "$source_dir/$program" "$stage/$program"
done
staged=$(cd "$stage" && sha256sum $programs)
[ "$staged" = "$compiled" ] ||
    { printf 'Redis binaries changed after compilation. Publication refused.\n' >&2; exit 1; }
printf '%s\n' incomplete >"$stage/incomplete"
printf '%s %s\n%s\n' "$version" "$tests" "$staged" >"$stage/version"
chmod 0644 "$stage/incomplete" "$stage/version"
# Keep the incomplete record visible if publication is interrupted.
cd "$bin"
if [ -n "$previous" ]; then
    current=$(TZ=UTC0 stat -c '%d:%i:%f:%u:%g:%z' .redis-setup-version $programs $aliases)
    [ "$tests" = passed ] && [ "$current" = "$previous" ] ||
        { printf 'Redis installation changed during rebuild. Publication refused.\n' >&2; exit 1; }
    mv -fT -- "$stage/incomplete" "$receipt"
    for program in $programs; do
        mv -fT -- "$stage/$program" "$bin/$program"
    done
else
    for name in $programs $aliases .redis-setup-version; do
        if [ -e "$name" ] || [ -L "$name" ]; then
            printf 'Redis publication refused: %s already exists\n' "$bin/$name" >&2
            exit 1
        fi
    done
    ln -T -- "$stage/incomplete" "$receipt"
    for program in $programs; do
        ln -T -- "$stage/$program" "$bin/$program"
    done
    for alias in $aliases; do
        ln -sT -- redis-server "$bin/$alias"
    done
fi
mv -fT -- "$stage/version" "$receipt"
PUBLISH

verify_version "$bin" || die 'Installed Redis version verification failed'
printf 'Redis %s installed in %s. Upstream Redis and Sentinel tests: %s.\n' "$version" "$bin" "$tests"
