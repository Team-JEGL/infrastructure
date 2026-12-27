#!/usr/bin/env bash
set -euo pipefail
# Run on a native Linux Docker host. Each invocation owns a new Compose project.
project="phase01-$(cat /proc/sys/kernel/random/uuid)"
topic=phase01.smoke.events
internal="internal-$project"
external="external-$project"
kcat_image=edenhill/kcat:1.7.1@sha256:8f16a5fed099931ce1122420b7473efe467ff9841d53680b99db25dd1723d711
export KAFKA_HOST_PORT=${KAFKA_HOST_PORT:-19092}
readonly KAFKA_UI_PORT=19080
[[ $KAFKA_HOST_PORT =~ ^[1-9][0-9]{0,4}$ && $KAFKA_HOST_PORT != 8080 ]] || exit 2
export KAFKA_NETWORK_NAME="$project-kafka"
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
bash scripts/web-port-check.sh
compose=(docker compose --env-file .env.example -p "$project" -f compose.yaml -f compose.local.yaml)
kcat() {
  local network=$1 bootstrap=$2
  shift 2
  timeout 35 docker run --rm -i --network "$network" "$kcat_image" -b "$bootstrap" -t "$topic" "$@"
}
cleanup() {
  status=$?
  if (( status != 0 )); then timeout 20 "${compose[@]}" ps -a || true; fi
  timeout 45 "${compose[@]}" down --volumes || { if (( status == 0 )); then status=1; fi; }
  exit "$status"
}
trap cleanup EXIT

timeout 210 "${compose[@]}" up -d --wait --wait-timeout 150 kafka kafka-ui
ui_url="http://127.0.0.1:$KAFKA_UI_PORT"
curl --fail --silent --show-error --max-time 10 "$ui_url/" >/dev/null
curl --fail --silent --show-error --max-time 10 "$ui_url/actuator/health" >/dev/null
for attempt in {1..18}; do
  if curl --fail --silent --show-error --max-time 5 "$ui_url/api/clusters" |
    jq -e 'any(.[]; .name == "phase01" and .status == "ONLINE")' >/dev/null; then
    break
  fi
  if (( attempt == 18 )); then
    echo 'Kafka UI did not report phase01 ONLINE.' >&2
    exit 1
  fi
  sleep 5
done

timeout 35 "${compose[@]}" exec -T kafka /opt/kafka/bin/kafka-topics.sh \
  --bootstrap-server kafka:29092 --create --topic "$topic" --partitions 3 --replication-factor 1
timeout 90 docker pull "$kcat_image"

# A peer container resolves kafka via Docker DNS and uses the internal listener.
printf '%s\n' "$internal" | kcat "$KAFKA_NETWORK_NAME" kafka:29092 -p 0 -X acks=all -P
received=$(kcat "$KAFKA_NETWORK_NAME" kafka:29092 -C -p 0 -o beginning -c 1 -q)
[[ "$received" == "$internal" ]]

# Linux host networking exercises the published listener and returned metadata.
host_bootstrap="127.0.0.1:$KAFKA_HOST_PORT"
printf '%s\n' "$external" | kcat host "$host_bootstrap" -p 1 -X acks=all -P
received=$(kcat host "$host_bootstrap" -C -p 1 -o beginning -c 1 -q)
[[ "$received" == "$external" ]]

before=$(timeout 20 "${compose[@]}" ps -q kafka)
# Replace the broker container while keeping the named volume.
timeout 170 "${compose[@]}" up -d --force-recreate --wait --wait-timeout 150 kafka
after=$(timeout 20 "${compose[@]}" ps -q kafka)
[[ -n "$before" && -n "$after" && "$before" != "$after" ]]
received=$(kcat "$KAFKA_NETWORK_NAME" kafka:29092 -C -p 0 -o beginning -c 1 -q)
[[ "$received" == "$internal" ]]
received=$(kcat host "$host_bootstrap" -C -p 1 -o beginning -c 1 -q)
[[ "$received" == "$external" ]]
echo 'Kafka internal and host produce/consume, Kafka UI, and persistence after recreation passed.'

# ACLs of config/kafka/acls.json and DLT replay on a separate throwaway SASL broker.
timeout 540 bash scripts/kafka-acl-check.sh
