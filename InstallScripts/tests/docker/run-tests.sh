#!/usr/bin/env bash
set -euo pipefail
umask 077

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
install_scripts=$(cd -- "$here/../.." && pwd -P)
results_root=$install_scripts/../.codex-work/redis-docker/results
label=org.redis-setup.redis-test.run
default_versions=(8.12.2 7.4.12 6.0.0 6.2.0 5.0.9 5.0.0)

usage() {
    printf '%s\n' 'Usage: bash run-tests.sh [--build-only|--smoke] [MAJOR.MINOR.PATCH ...]' \
        '       bash run-tests.sh --cleanup redis-setup-test-RUN_ID'
}

die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

mode=full
case ${1:-} in
    --build-only|--smoke|--cleanup) mode=${1#--}; shift ;;
    -h|--help) usage; exit 0 ;;
esac

if [[ $mode == cleanup ]]; then
    [[ $# == 1 && $1 =~ ^redis-setup-test-[0-9a-f]{24}$ ]] || { usage >&2; exit 2; }
    TEST_PROJECT=$1
else
    versions=("$@")
    if (( $# == 0 )); then versions=("${default_versions[@]}"); fi
    for version in "${versions[@]}"; do
        [[ $version =~ ^[5-8]\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { usage >&2; exit 2; }
    done
    run_id=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
    [[ $run_id =~ ^[0-9a-f]{24}$ ]] || die 'could not generate a project identifier'
    TEST_PROJECT=redis-setup-test-$run_id
fi

# Suppress MSYS rewriting of Linux paths for Docker exec. A relative Compose
# file name is interpreted natively by docker.exe from the project directory.
export MSYS2_ARG_CONV_EXCL='*' MSYS_NO_PATHCONV=1 COMPOSE_DISABLE_ENV_FILE=1
TEST_IMAGE=$TEST_PROJECT:tools
export TEST_PROJECT TEST_IMAGE
cd "$install_scripts"

evidence=$results_root/$TEST_PROJECT
if [[ $mode == cleanup ]]; then
    [[ -f $evidence/engine ]] || die "missing run metadata at $evidence/engine"
    { read -r context; read -r expected_engine; } < "$evidence/engine"
else
    [[ -z ${DOCKER_HOST:-} || -n ${DOCKER_CONTEXT:-} ]] || die 'select a named Docker context with DOCKER_CONTEXT to pin the engine'
    context=$(docker context show | tr -d '\r')
fi
[[ -n $context ]] || die 'Docker context could not be determined'

engine() { docker --context "$context" "$@"; }
compose() { engine compose -p "$TEST_PROJECT" -f tests/docker/compose.yaml "$@"; }
engine_id=$(engine info --format '{{.ID}}' | tr -d '\r')
[[ -n $engine_id ]] || die 'Docker engine identifier is unavailable'
same_engine() { [[ $(engine info --format '{{.ID}}' | tr -d '\r') == "$engine_id" ]]; }

inventory() {
    local directory=$1 resource
    for resource in containers networks volumes images image-tags; do
        list_resources "$resource" | sort -u > "$directory/$resource" || return 1
    done
}

inventory_baseline() {
    local directory=$1 resource
    inventory "$directory" || return 1
    mkdir -- "$directory/concurrent" || return 1
    for resource in containers networks volumes images image-tags; do
        list_resources "$resource" --filter "label=$label" |
            sort -u > "$directory/concurrent/$resource" || return 1
    done
}

list_resources() {
    local kind=$1
    shift
    case $kind in
        containers) engine container ls --all --no-trunc --format '{{.ID}}' "$@" ;;
        networks) engine network ls --no-trunc --format '{{.ID}}' "$@" ;;
        volumes) engine volume ls --format '{{.Name}}' "$@" ;;
        images) engine image ls --all --no-trunc --format '{{.ID}}' "$@" ;;
        image-tags) engine image ls --all --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' "$@" ;;
    esac | tr -d '\r'
}

owned_resources() {
    list_resources "$1" --filter "label=$label=$TEST_PROJECT" | sort -u
}

report_owned() {
    local kind ids failed=0
    for kind in containers networks volumes images; do
        if ! ids=$(owned_resources "$kind"); then
            printf 'BLOCKED inventory kind=%s project=%s\n' "$kind" "$TEST_PROJECT" >&2
            failed=1
        elif [[ -n $ids ]]; then
            printf '%s\n' "$ids" | sed "s/^/$kind /"
        fi
    done
    return "$failed"
}

compose_scope() {
    local kind ids failed=0
    for kind in containers networks volumes; do
        if ids=$(list_resources "$kind" --filter "label=com.docker.compose.project=$TEST_PROJECT"); then
            if [[ -n $ids ]]; then printf '%s\n' "$ids" | sed "s/^/$kind /"; fi
        else
            printf 'BLOCKED Compose inventory kind=%s project=%s\n' "$kind" "$TEST_PROJECT" >&2
            failed=1
        fi
    done
    return "$failed"
}

remove_image() {
    local tag_id ids id tags failed=0
    tag_id=$(list_resources images --filter "reference=$TEST_IMAGE") || return 1
    ids=$(owned_resources images) || return 1
    if [[ -n $tag_id ]] && ! grep -Fxq -- "$tag_id" <<< "$ids"; then
        printf 'FAIL image ownership check tag=%s\n' "$TEST_IMAGE" >&2
        failed=1
    fi
    for id in $ids; do
        tags=$(engine image inspect --format '{{join .RepoTags " "}}' "$id" | tr -d '\r') || return 1
        if [[ -n $tags && $tags != "$TEST_IMAGE" ]]; then
            printf 'FAIL run image has an unexpected tag id=%s\n' "$id" >&2
            failed=1
            continue
        fi
        engine image rm --no-prune "$id" >/dev/null || failed=1
    done
    return "$failed"
}

remove_owned() {
    local kind=$1 ids id failed=0
    ids=$(owned_resources "$kind") || return 1
    for id in $ids; do
        case $kind in
            containers)
                engine container stop --time 3 "$id" >/dev/null || true
                engine container rm --force "$id" >/dev/null || failed=1
                ;;
            networks) engine network rm "$id" >/dev/null || failed=1 ;;
            volumes) engine volume rm "$id" >/dev/null || failed=1 ;;
        esac
    done
    return "$failed"
}

cleanup_resources() {
    local kind remaining failed=0
    if ! same_engine; then
        printf 'FAIL cleanup engine unavailable or replaced for context=%s\n' "$context" >&2
        return 1
    fi
    for kind in containers networks volumes; do
        remove_owned "$kind" || failed=1
    done
    remove_image || failed=1
    if remaining=$(report_owned); then
        if [[ -n $remaining ]]; then
            printf 'FAIL cleanup resources still owned by %s\n%s\n' "$TEST_PROJECT" "$remaining" >&2
            failed=1
        fi
    else
        printf 'FAIL cleanup ownership inventory could not be verified\n' >&2
        failed=1
    fi
    if remaining=$(compose_scope); then
        if [[ -n $remaining ]]; then
            printf 'FAIL Compose project has resources without verified ownership %s\n%s\n' "$TEST_PROJECT" "$remaining" >&2
            failed=1
        fi
    else
        printf 'FAIL Compose project inventory could not be verified\n' >&2
        failed=1
    fi
    if (( ! failed )); then printf 'PASS cleanup no run-owned Docker resources remain project=%s\n' "$TEST_PROJECT"; fi
    return "$failed"
}

if [[ $mode == cleanup ]]; then
    [[ $expected_engine == "$engine_id" ]] || die 'recorded Docker engine does not match the current engine'
    cleanup_resources
    exit
fi

[[ $(engine info --format '{{.OSType}}' | tr -d '\r') == linux ]] || die 'Docker must be configured for Linux containers'
mkdir -p -- "$results_root"
mkdir -- "$evidence"
mkdir -- "$evidence/before" "$evidence/after"
printf '%s\n' "$context" "$engine_id" > "$evidence/engine"
exec > >(trap '' HUP INT TERM; exec tee -a "$evidence/run.log") 2>&1
printf 'project=%s context=%s engine=%s\nEvidence: %s\n' "$TEST_PROJECT" "$context" "$engine_id" "$evidence"

existing=$(report_owned) || die 'could not establish empty run ownership scope'
[[ -z $existing ]] || die 'generated run label already exists'
existing=$(compose_scope) || die 'could not verify empty Compose project scope'
[[ -z $existing ]] || die 'generated Compose project already exists'
existing=$(list_resources images --filter "reference=$TEST_IMAGE") || die 'could not verify image tag availability'
[[ -z $existing ]] || die 'generated image tag already exists'
inventory_baseline "$evidence/before" || die 'could not capture the pre-existing resource inventory'

active_job=
stage=setup
wait_for() {
    local status=0
    "$@" <&0 &
    active_job=$!
    wait "$active_job" || status=$?
    active_job=
    return "$status"
}

container_diagnostics() {
    local ids id
    ids=$(owned_resources containers) || return 1
    for id in $ids; do
        engine inspect --format '{{.Name}} {{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' "$id" || return 1
    done
}

finish() {
    local original=$? result=0 kind missing unexplained status
    trap - EXIT
    trap '' HUP INT TERM
    printf 'test_exit=%s stage=%s\n' "$original" "$stage"
    if (( original )); then
        printf 'FAIL test stage=%s exit=%s (raw service logs and configuration omitted)\n' "$stage" "$original"
        container_diagnostics || printf 'BLOCKED capturing failure container state\n'
    fi
    if [[ -n $active_job ]]; then
        if [[ $stage == release-build || $stage == runtime ]]; then
            # Terminate the long-running build by removing only this run's
            # containers. Other mutations, including image build and Compose
            # up, must settle before enumerating and removing their resources.
            if same_engine; then remove_owned containers || true; fi
        fi
        wait "$active_job" || true
    fi
    report_owned > "$evidence/owned-before-cleanup" || result=1
    cleanup_resources || result=1
    report_owned > "$evidence/owned-after-cleanup" || result=1
    if same_engine && inventory "$evidence/after"; then
        for kind in containers networks volumes images image-tags; do
            missing=$(comm -23 "$evidence/before/$kind" "$evidence/after/$kind")
            status=preserved
            if [[ -n $missing ]]; then
                printf '%s\n' "$missing" > "$evidence/after/missing-$kind"
                unexplained=$(comm -23 "$evidence/after/missing-$kind" "$evidence/before/concurrent/$kind")
                status='inventory changed in other labeled test runs'
                if [[ -n $unexplained ]]; then
                    status='missing from final inventory'
                    result=1
                fi
            fi
            printf 'inventory %s before=%s after=%s pre-existing=%s\n' "$kind" \
                "$(wc -l < "$evidence/before/$kind")" "$(wc -l < "$evidence/after/$kind")" "$status"
        done
    else
        printf 'FAIL cleanup could not capture post-test inventory\n' >&2
        result=1
    fi
    if (( result )); then
        printf 'FAIL automatic cleanup test_exit=%s. Recovery: bash tests/docker/run-tests.sh --cleanup %s\n' \
            "$original" "$TEST_PROJECT" >&2
        exit 125
    fi
    exit "$original"
}

trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Use a random private /24 so Docker can reserve fixed runtime addresses. If
# this subnet overlaps an existing Docker network, Compose refuses creation.
read -r subnet_high subnet_low < <(od -An -N2 -tu1 /dev/urandom)
export TEST_SUBNET_PREFIX="10.$subnet_high.$subnet_low"

stage=image-build
wait_for engine build --label "$label=$TEST_PROJECT" --tag "$TEST_IMAGE" --file tests/docker/Dockerfile .

start_nodes() {
    local node
    wait_for compose up -d --no-recreate --no-build --pull never "$@" || return $?
    for node in "$@"; do
        compose exec -T build tar -C /usr/local/bin -cf - \
            .redis-setup-version redis-server redis-cli redis-benchmark redis-sentinel redis-check-rdb redis-check-aof |
            compose exec -T "$node" tar -C /usr/local/bin -xf - || return $?
    done
}

if [[ $mode == smoke ]]; then
    stage=smoke
    wait_for compose up -d --no-recreate --no-build --pull never node1 client
    compose exec -T node1 df -h / /tmp
    compose exec -T node1 stat -fc 'cgroup=%T' /sys/fs/cgroup
    printf 'PASS disposable Linux network and containers\n'
    exit 0
fi

first_failure=0
first_failed_stage=
for version in "${versions[@]}"; do
    stage=build-container
    wait_for compose up -d --no-recreate --no-build --pull never build
    stage=release-build
    status=0
    wait_for compose exec -T build runuser -u redis-build -- bash tests/docker/build-release.sh "$version" || status=$?
    if (( status == 0 )); then
        stage=publication-trust
        wait_for compose exec -T build bash -pe -c '
            receipt=/usr/local/bin/.redis-setup-version
            before=$(stat -c "%i:%z" "$receipt")
            runuser -u redis-build -- sh scripts/build.sh "$1"
            runuser -u redis-build -- sh scripts/build.sh "$1" --skip-tests
            [[ $(head -n 1 "$receipt") == "$1 passed" && $(stat -c "%i:%z" "$receipt") == "$before" ]]
            if runuser -u redis-build -- sh scripts/build.sh "$1" --skip-tests --skip-tests 2>/dev/null; then
                exit 1
            fi
            source scripts/install-redis.sh
            setup_init redis
            setup_lock
            setup_version
            setup_service_account fresh
            ROLE=sentinel
            setup_version
            setup_service_account fresh
            printf "PASS repeated build, installer binary trust and service accounts %s\n" "$VERSION"
        ' bash "$version" || status=$?
    fi
    if (( status == 0 )) && [[ $mode == full ]]; then
        stage=runtime
        start_nodes node1 client
        set +e
        runtime_body() {
            set -euo pipefail
            source "$here/runtime-tests.sh"
            run_runtime_tests "$version"
        }
        wait_for runtime_body
        status=$?
        set -e
    fi
    printf 'release=%s stage=%s exit=%s\n' "$version" "$stage" "$status"
    if (( status )); then
        container_diagnostics || printf 'BLOCKED capturing failure container state\n'
        if (( first_failure == 0 )); then
            first_failure=$status
            first_failed_stage=$stage
        fi
    fi
    stage=release-teardown
    remove_owned containers
done
stage=${first_failed_stage:-complete}
exit "$first_failure"
