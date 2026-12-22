#!/bin/bash
# Applies the Mongo and ClickHouse migrations of PIPER_IMAGE_TAG before a deploy.
#
# Run by `make migrate`, which `make up` runs first (skip it with SKIP_MIGRATE=1).
# Runs each migration job in its own short-lived stack and waits for it. Exits
# non-zero on the first failed job, so the services are never rolled onto a
# schema that is behind. It never touches the main stack's services: on a new
# environment `make install` starts the databases first.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(dirname "$script_dir")"
# shellcheck source=install/components/wait_for_service.sh
source "$root_dir/install/components/wait_for_service.sh"

: "${SWARM_STACK_NAME:?is not set, run through make or export config/swarm.env}"
: "${PIPER_IMAGE_TAG:?is not set, run through make or export config/swarm.env}"
MIGRATE_TIMEOUT="${MIGRATE_TIMEOUT:-1800}"

components_dir="$root_dir/components"
migrate_stack="${SWARM_STACK_NAME}-migrate"
poll_interval=5

# Services the migrations need. They must already run: this script never
# creates or updates them.
data_services=(mongo redis clickhouse kafka)

check_data_services() {
    local service
    for service in "${data_services[@]}"; do
        if ! is_service_running "$SWARM_STACK_NAME" "$service"; then
            log_error "${SWARM_STACK_NAME}_${service} is not running. On a new environment run 'make install'."
            return 1
        fi
    done
}

remove_migrate_stack() {
    if grep -qx "$migrate_stack" <<<"$(docker stack ls --format '{{.Name}}')"; then
        docker stack rm "$migrate_stack" >/dev/null
    fi

    while [ -n "$(docker service ls -q --filter "label=com.docker.stack.namespace=$migrate_stack")" ]; do
        sleep 1
    done
}

# Prints the state of the job's only task: its first word, e.g. Running,
# Complete, Failed, Rejected. Empty while no task exists yet.
task_state() {
    local service="$1"
    docker service ps "$service" --no-trunc --format '{{.CurrentState}}' 2>/dev/null \
        | head -n1 | awk '{print $1}' || true
}

run_job() {
    local job="$1"
    local service="${migrate_stack}_${job}"

    log_info "Running $job with image tag $PIPER_IMAGE_TAG..."
    docker stack deploy -c "$components_dir/jobs/$job-job.yaml" "$migrate_stack" --with-registry-auth

    local elapsed=0 state=""
    while [ "$elapsed" -lt "$MIGRATE_TIMEOUT" ]; do
        state="$(task_state "$service")"
        case "$state" in
            Complete)
                docker service logs --raw "$service" 2>&1 || true
                log_info "$job completed."
                return 0
                ;;
            Failed | Rejected | Shutdown | Orphaned)
                break
                ;;
        esac
        sleep "$poll_interval"
        elapsed=$((elapsed + poll_interval))
    done

    docker service ps "$service" --no-trunc || true
    docker service logs --raw "$service" 2>&1 || true
    if [ "$elapsed" -ge "$MIGRATE_TIMEOUT" ]; then
        log_error "$job did not finish within ${MIGRATE_TIMEOUT}s (last state: ${state:-none})."
    else
        log_error "$job ended in state $state. The deploy is stopped."
    fi
    return 1
}

main() {
    trap remove_migrate_stack EXIT

    check_data_services
    remove_migrate_stack

    run_job mongo-init
    remove_migrate_stack
    run_job clickhouse-init

    log_info "Migrations applied."
}

main "$@"
