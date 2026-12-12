#!/usr/bin/env bash
# shellcheck shell=bash
# Compose model of a running MN56 test set for the E2E runner (mn56-auth-e2e.sh).
# Source it after mn56_ports; offline checks in mn56-e2e-compose-check.sh.

# shellcheck source=scripts/mn56-social-content-stack.sh
source scripts/mn56-social-content-stack.sh
# shellcheck source=scripts/mn56-test-guard.sh
source scripts/mn56-test-guard.sh

# mn56_e2e_compose STATE PROJECT OFFSET: export the stack environment and set
# compose to the same files mn56-stack.sh start used, ending with the Guard
# override (jegl.* owner labels, memswap_limit). The runner restarts Kafka with
# "compose up --no-deps kafka"; without the override that recreates Kafka
# unlabelled and without memswap_limit, and the janitor then skips the set.
mn56_e2e_compose() {
  local state=$1 project=$2 offset=$3
  export RESOURCE_FIXTURES="$state" DATA_SECRET_DIR="$state/data"
  export SEAWEED_S3_CONFIG="$state/seaweed.json" KAFKA_NETWORK_NAME="${project}_kafka"
  KAFKA_CLUSTER_ID=$(cat "$state/kafka-id") || return
  export KAFKA_CLUSTER_ID
  compose=(docker compose --env-file /dev/null -p "$project" -f compose.yaml -f compose.data.yaml
    -f compose.mail-storage.yaml -f compose.resources.measure.yaml -f compose.resources.yaml
    -f compose.backend-smoke.yaml -f compose.mn56.yaml)
  mn56_social_content_compose "$state" "$offset" || return
  if [[ -d $state/interface ]]; then compose+=(-f compose.mn56-interface.yaml); fi
  # mn56-stack.sh writes the override at start, after the same overlays.
  if [[ ! -r $state/jegl-guard.yaml ]]; then
    printf 'Missing %s: start the stack with mn56-stack.sh start (Test Guard).\n' "$state/jegl-guard.yaml" >&2
    return 2
  fi
  guard_reuse
}
