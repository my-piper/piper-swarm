#!/bin/bash
# Starts the data services on a new environment, so the migrations have
# databases to run against before the rest of the stack exists.
#
# Run by `make install` only. `make up` never runs it: updating a live stack
# must not touch its databases before the main deploy.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(dirname "$(dirname "$script_dir")")"
# shellcheck source=install/components/wait_for_service.sh
source "$script_dir/wait_for_service.sh"

: "${SWARM_STACK_NAME:?is not set, run through make or export config/swarm.env}"

components_dir="$root_dir/components"
data_components=(mongo redis clickhouse redpanda)
data_services=(mongo redis clickhouse kafka)

main() {
    # clickhouse.yaml declares no networks of its own, so the files are deployed
    # together. The <component>.local.yaml overrides are included to match the
    # main deploy, which would otherwise recreate the services right after.
    local files=() component
    for component in "${data_components[@]}"; do
        files+=(-c "$components_dir/$component.yaml")
        if [ -f "$components_dir/$component.local.yaml" ]; then
            files+=(-c "$components_dir/$component.local.yaml")
        fi
    done

    log_info "Starting data services: ${data_services[*]}"
    docker stack deploy "${files[@]}" "$SWARM_STACK_NAME" --with-registry-auth
    wait_for_services "$SWARM_STACK_NAME" "${data_services[@]}"
}

main "$@"
