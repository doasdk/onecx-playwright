#!/bin/sh
set -eu
umask 077

mode="${1:?Expected matrix, run, or report}"
case "$mode" in matrix|run|report) ;; *) echo "Unsupported orchestration mode" >&2; exit 2 ;; esac
: "${ORCHESTRATOR_IMAGE:?Set ORCHESTRATOR_IMAGE to a pinned orchestrator image}"
: "${CONFIG_PATH:=integration/integration.config.json}"
case "$CONFIG_PATH" in /*|../*|*/../*|*/..|..) echo "Config must be relative to the checkout" >&2; exit 2 ;; esac

root=$(pwd)
mkdir -p "$root/.onecx-ci" "$root/results"
state="$root/.onecx-ci/launch.$$"
if ! mkdir "$state"; then echo "Launcher state directory collision; refusing to overwrite files." >&2; exit 2; fi
volume=""
container=""
cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    cleanup_status=0
    if [ -n "$container" ]; then
        if ! docker stop --time 30 "$container" >>"$state/private.log" 2>&1; then
            echo "Cleanup failed: could not stop orchestrator container." >&2
            cleanup_status=1
        fi
        if ! docker cp "$container:$mountpoint/results/." "$root/results" >>"$state/private.log" 2>&1; then
            echo "Cleanup failed: could not export integration results." >&2
            cleanup_status=1
        fi
        if ! docker rm -f "$container" >>"$state/private.log" 2>&1; then
            echo "Cleanup failed: could not remove orchestrator container." >&2
            cleanup_status=1
        fi
    fi
    if [ -n "$volume" ]; then
        if ! docker volume rm -f "$volume" >>"$state/private.log" 2>&1; then
            echo "Cleanup failed: could not remove integration volume." >&2
            cleanup_status=1
        fi
    fi
    if ! rm -f "$state/environments.json" "$state/data.json" "$state/agent-config.json"; then
        echo "Cleanup failed: could not remove local integration secret files." >&2
        cleanup_status=1
    fi
    if [ "$status" -eq 0 ]; then status=$cleanup_status; fi
    if [ "$status" -ne 0 ]; then
        echo "Integration $mode failed; inspect exported summaries. Raw logs are not published." >&2
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

echo "Preparing integration $mode..." >&2
# An explicit name keeps the volume from being treated as anonymous: Podman deletes
# anonymous volumes together with the first `--rm` container that used them.
volume_name=$(printf '%s' "onecx-${GITHUB_RUN_ID:-local}-${RUN_ID:-$mode}-$$-$(date +%s)" | tr -c 'A-Za-z0-9_.-' '-')
volume=$(docker volume create "$volume_name")
mountpoint=$(docker volume inspect "$volume" --format '{{.Mountpoint}}')
case "$mountpoint" in /*) ;; *) echo "A Linux Docker daemon is required" >&2; exit 2 ;; esac

# Nested container bind mounts resolve on the daemon, not inside the orchestrator.
docker run --rm --entrypoint sh \
    --mount "type=volume,src=$volume,dst=$mountpoint" \
    "$ORCHESTRATOR_IMAGE" -c 'mkdir -p "$1/source" "$1/results" "$1/work" "$1/secrets/docker"' sh "$mountpoint" \
    >"$state/private.log" 2>&1

set -- docker create --init \
    --mount "type=volume,src=$volume,dst=$mountpoint" \
    --workdir "$mountpoint/source" \
    -e "CI=${CI:-}" \
    -e "ONECX_CONFIG_SOURCE_ROOT=$mountpoint/source" \
    -e "TMPDIR=$mountpoint/work" \
    -e "ONECX_MATRIX_INDEX_FILE=$mountpoint/results/matrix-index-input.json"
if [ "$mode" = run ]; then
    : "${RUN_ID:?Matrix run requires RUN_ID}"
    # The source of a bind mount resolves on the daemon's host. A rootless daemon (for
    # example Podman) serves its socket elsewhere, so allow overriding the host-side path.
    set -- "$@" --network host \
        --mount "type=bind,src=${DOCKER_SOCKET_HOST_PATH:-/var/run/docker.sock},dst=/var/run/docker.sock" \
        -e "RUN_ID=$RUN_ID"
    if [ -n "${DOCKER_SOCKET_HOST_PATH:-}" ]; then
        # Containers started by the orchestrator mount the socket by the same host-side path.
        # TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE is the testcontainers setting for it (to be
        # verified against the pinned testcontainers version).
        set -- "$@" -e "DOCKER_SOCKET_HOST_PATH=$DOCKER_SOCKET_HOST_PATH" \
            -e "TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=$DOCKER_SOCKET_HOST_PATH"
    fi
fi
# Extra `docker create` arguments for the orchestrator container, split on whitespace, for
# example `--security-opt label=type:container_runtime_t` on SELinux hosts with a Podman socket.
# shellcheck disable=SC2086
if [ -n "${ORCHESTRATOR_CREATE_ARGS:-}" ]; then set -- "$@" $ORCHESTRATOR_CREATE_ARGS; fi
if [ -n "${E2E_IMAGE:-}" ]; then set -- "$@" -e "E2E_IMAGE=$E2E_IMAGE"; fi
if [ -n "${DOCKER_CONFIG:-}" ] && [ -f "$DOCKER_CONFIG/config.json" ]; then
    set -- "$@" -e "DOCKER_CONFIG=$mountpoint/secrets/docker"
fi
if [ -n "${ENVIRONMENTS_JSON:-}" ]; then
    set -- "$@" -e "ENVIRONMENTS_JSON_FILE=$mountpoint/secrets/environments.json"
fi
if [ -n "${TEST_DATA_JSON:-}" ]; then
    set -- "$@" -e "TEST_DATA_JSON_FILE=$mountpoint/secrets/data.json"
fi
if [ "$mode" = run ] && [ -n "${AGENT_CONFIG_JSON:-}" ]; then
    set -- "$@" -e "AGENT_CONFIG_JSON_FILE=$mountpoint/secrets/agent-config.json"
fi
set -- "$@" "$ORCHESTRATOR_IMAGE" "$mode" \
    --config "$mountpoint/source/$CONFIG_PATH" \
    --results "$mountpoint/results" --work "$mountpoint/work"
if [ "$mode" = run ]; then
    : "${MATRIX_SELECTION_BASE64:?Matrix run requires a selection}"
    set -- "$@" --selection "$MATRIX_SELECTION_BASE64"
fi
container=$("$@")
echo "Staging configuration and source (excluding dependencies and generated artifacts)..." >&2
tar --exclude=.git --exclude=.onecx-ci --exclude=results \
    --exclude=node_modules --exclude=.angular --exclude=dist \
    --exclude=integration-tests --exclude=test-results --exclude=playwright-report \
    --exclude=allure-results --exclude=allure-report --exclude=blob-report \
    -cf - . |
    docker cp - "$container:$mountpoint/source" >>"$state/private.log" 2>&1
if [ "$mode" = report ]; then
    docker cp "$root/results/." "$container:$mountpoint/results" >>"$state/private.log" 2>&1
fi
if [ -n "${DOCKER_CONFIG:-}" ] && [ -f "$DOCKER_CONFIG/config.json" ]; then
    docker cp "$DOCKER_CONFIG/." "$container:$mountpoint/secrets/docker" >>"$state/private.log" 2>&1
fi
if [ -n "${ENVIRONMENTS_JSON:-}" ]; then
    printf '%s' "$ENVIRONMENTS_JSON" >"$state/environments.json"
    docker cp "$state/environments.json" "$container:$mountpoint/secrets/environments.json" >>"$state/private.log" 2>&1
fi
if [ -n "${TEST_DATA_JSON:-}" ]; then
    printf '%s' "$TEST_DATA_JSON" >"$state/data.json"
    docker cp "$state/data.json" "$container:$mountpoint/secrets/data.json" >>"$state/private.log" 2>&1
fi
if [ "$mode" = run ] && [ -n "${AGENT_CONFIG_JSON:-}" ]; then
    printf '%s' "$AGENT_CONFIG_JSON" >"$state/agent-config.json"
    docker cp "$state/agent-config.json" "$container:$mountpoint/secrets/agent-config.json" >>"$state/private.log" 2>&1
fi
unset ENVIRONMENTS_JSON TEST_DATA_JSON AGENT_CONFIG_JSON
echo "Executing integration $mode..." >&2
if [ "$mode" = matrix ]; then
    docker start -a "$container" >"$state/matrix.json" 2>>"$state/private.log"
    cp "$state/matrix.json" "$root/.onecx-ci/matrix.json"
else
    docker start -a "$container" >>"$state/private.log" 2>&1
fi
code=$(docker inspect "$container" --format '{{.State.ExitCode}}')
test "$code" = 0
echo "Integration $mode completed; exporting results." >&2
