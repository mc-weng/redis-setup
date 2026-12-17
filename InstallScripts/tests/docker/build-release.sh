#!/usr/bin/env bash
set -euo pipefail
umask 077

# Pass through the actual production build commands. Keep raw upstream output
# in the disposable build container because test failures can echo AUTH values.
case ${0##*/} in
    wget)
        status=0
        /usr/bin/wget --timeout=30 --tries=2 "$@" > "$QUALIFICATION_TMP/download.log" 2>&1 || status=$?
        printf 'download release=%s exit=%s url=%s\n' "$QUALIFICATION_VERSION" "$status" "${!#}"
        exit "$status"
        ;;
    make)
        case "${*}" in
            '-C src all') stage=compile ;;
            '-C src test') stage=upstream-redis ;;
            '-C src test-sentinel') stage=upstream-sentinel ;;
            *) exec /usr/bin/make "$@" ;;
        esac
        status=0
        printf 'BEGIN %s release=%s command=make %s\n' "$stage" "$QUALIFICATION_VERSION" "$*"
        /usr/bin/make "$@" > "$QUALIFICATION_TMP/$stage.log" 2>&1 || status=$?
        if (( status )); then outcome=FAIL; else outcome=PASS; fi
        printf '%s %s release=%s exit=%s\n' "$outcome" "$stage" "$QUALIFICATION_VERSION" "$status"
        if (( status )); then
            # Preserve classifications and counts without writing raw test lines.
            awk '/fatal error:/{compiler++} /undefined reference|multiple definition of/{linker++} /\[err\]|\[exception\]/{tests++}
                 /Killed|Out of memory/{killed++}
                 END {printf "build diagnostics compiler_errors=%d linker_errors=%d test_errors=%d killed_markers=%d\n",
                              compiler, linker, tests, killed}' "$QUALIFICATION_TMP/$stage.log"
            if [[ $stage == upstream-* ]]; then
                find tests -type f -name '*.tcl' > "$QUALIFICATION_TMP/test-sources"
                awk '
                    FILENAME == ARGV[1] { source[$0] = 1; next }
                    /\[err\]|\[exception\]/ {
                        if (match($0, /tests\/(unit|integration|sentinel|cluster)\/[a-zA-Z0-9_\/.-]+\.tcl/)) {
                            path = substr($0, RSTART, RLENGTH)
                            if (path in source) print "failed upstream source " path
                        }
                    }
                    /[Tt]ime[d ]out|[Tt]imeout/ { timeout++ }
                    /[Cc]onnection refused/ { refused++ }
                    /[Aa]ssertion failed|[Ff]ailed assertion/ { assertions++ }
                    END {printf "upstream diagnostics timeouts=%d refused=%d assertion_markers=%d\n",
                                timeout, refused, assertions}
                ' "$QUALIFICATION_TMP/test-sources" "$QUALIFICATION_TMP/$stage.log" | sort -u
            fi
            exit "$status"
        fi
        touch "$QUALIFICATION_TMP/$stage.passed"
        exit 0
        ;;
esac

version=$1
cd /opt/InstallScripts
if (( EUID == 0 )); then
    printf 'FAIL build helper requires an unprivileged user\n' >&2
    exit 1
fi

work=$(mktemp -d /tmp/redis-qualification.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$work/bin"
cp -- "${BASH_SOURCE[0]}" "$work/bin/tool"
chmod 0700 "$work/bin/tool"
ln -s tool "$work/bin/wget"
ln -s tool "$work/bin/make"
export QUALIFICATION_VERSION=$version QUALIFICATION_TMP=$work
export PATH="$work/bin:$PATH" MAKEFLAGS=-j4
printf 'BEGIN release=%s uid=%s command=sh scripts/build.sh %s MAKEFLAGS=%s\n' "$version" "$EUID" "$version" "$MAKEFLAGS"
status=0
sh scripts/build.sh "$version" || status=$?
if (( status )); then
    printf 'FAIL build.sh release=%s exit=%s\n' "$version" "$status"
    exit "$status"
fi
for stage in compile upstream-redis upstream-sentinel; do
    [[ -f $work/$stage.passed ]] || { printf 'FAIL missing %s execution\n' "$stage"; exit 1; }
done
[[ $(head -n 1 /usr/local/bin/.redis-setup-version) == "$version passed" ]] || exit 1
printf 'PASS build.sh and binary publication release=%s exit=0\n' "$version"
/usr/local/bin/redis-server --version
/usr/local/bin/redis-cli --version
/usr/local/bin/redis-sentinel --version
