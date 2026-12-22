#!/usr/bin/env bash
# Prints or applies the ALLOW ACLs declared in config/kafka/acls.json.
#
#   scripts/kafka-acls.sh                     print the kafka-acls.sh arguments, one ACL per line
#   scripts/kafka-acls.sh --apply --container NAME --bootstrap HOST:PORT --command-config PATH
#
# --apply runs /opt/kafka/bin/kafka-acls.sh inside the running Kafka container NAME
# with an admin client configuration PATH that exists inside that container.
# Adding an ACL that already exists is a no-op, so --apply can be re-run.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
acls_file=${KAFKA_ACLS_FILE:-$root/config/kafka/acls.json}
apply=false container='' bootstrap='' command_config=''
usage() { sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
while (( $# )); do
  case $1 in
    --apply) apply=true; shift ;;
    --container) container=${2:?}; shift 2 ;;
    --bootstrap) bootstrap=${2:?}; shift 2 ;;
    --command-config) command_config=${2:?}; shift 2 ;;
    *) usage ;;
  esac
done

# One tab-separated line per ACL: principal, resource flag, resource name, operation.
rows=$(jq -er '
  def fail($m): error("acls.json: " + $m);
  .principals as $p |
  if (.acls | type) != "array" or (.acls | length) == 0 then fail("no acls") else . end |
  .acls[] |
  ($p[.principal] // fail("unknown principal " + (.principal | tostring))) as $principal |
  (if .resourceType == "topic" then "--topic" elif .resourceType == "group" then "--group"
   else fail("unsupported resourceType " + (.resourceType | tostring)) end) as $flag |
  if (.name | type) != "string" or (.name | test("^[A-Za-z0-9._-]+$") | not) then fail("bad name") else . end |
  .name as $name |
  .operations[] |
  if IN("Read", "Write", "Describe") then . else fail("unsupported operation " + tostring) end |
  [$principal, $flag, $name, .] | @tsv
' "$acls_file")

while IFS=$'\t' read -r principal flag name operation; do
  args=(--add --allow-principal "$principal" --allow-host '*' --operation "$operation"
    "$flag" "$name" --resource-pattern-type literal)
  if [[ $apply == true ]]; then
    [[ -n $container && -n $bootstrap && -n $command_config ]] || usage
    timeout 60 docker exec "$container" /opt/kafka/bin/kafka-acls.sh \
      --bootstrap-server "$bootstrap" --command-config "$command_config" "${args[@]}" >/dev/null
    printf 'APPLIED %s %s %s %s\n' "$principal" "$operation" "${flag#--}" "$name"
  else
    printf '%s\n' "${args[*]}"
  fi
done <<<"$rows"
