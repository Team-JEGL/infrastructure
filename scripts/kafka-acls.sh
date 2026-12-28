#!/usr/bin/env bash
# Prints, applies, removes or verifies the ALLOW ACLs declared in config/kafka/acls.json.
#
#   scripts/kafka-acls.sh                     print the kafka-acls.sh arguments, one ACL per line
#   scripts/kafka-acls.sh --plan              print the resolved ACLs, consumers and DLT replays as TSV
#   scripts/kafka-acls.sh (--apply | --remove | --verify) --container NAME --bootstrap HOST:PORT --command-config PATH
#
# --apply adds every declared ACL, --remove deletes every declared ACL (rollback) and
# --verify compares the broker's ACL list with the declaration: it fails on a missing
# declared ACL and on any ACL that is not declared. They run /opt/kafka/bin/kafka-acls.sh
# inside the running Kafka container NAME with an admin client configuration PATH that
# exists inside that container. Adding an existing ACL or removing a missing one is a no-op.
# Names declared with {"env": VAR} are read from the environment; all of them must be set
# for --plan, --apply, --remove and --verify, so the declaration is always handled as a whole.
# KAFKA_ACLS_PARALLEL (default 1) is the number of kafka-acls.sh calls --apply and --remove run at a time.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
acls_file=${KAFKA_ACLS_FILE:-$root/config/kafka/acls.json}
mode=print container='' bootstrap='' command_config=''
parallel=${KAFKA_ACLS_PARALLEL:-1}
[[ $parallel =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid KAFKA_ACLS_PARALLEL' >&2; exit 2; }
usage() { sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
while (( $# )); do
  case $1 in
    --plan) mode=plan; shift ;;
    --apply) mode=apply; shift ;;
    --remove) mode=remove; shift ;;
    --verify) mode=verify; shift ;;
    --container) container=${2:?}; shift 2 ;;
    --bootstrap) bootstrap=${2:?}; shift 2 ;;
    --command-config) command_config=${2:?}; shift 2 ;;
    *) usage ;;
  esac
done
case $mode in
  apply | remove | verify) [[ -n $container && -n $bootstrap && -n $command_config ]] || usage ;;
esac

# Tab-separated lines:
#   ACL <principal> <--topic|--group> <name> <Operation>      one per declared ALLOW ACL
#   CONSUMER <principal> <topic> <group>                      one per declared consumer
#   REPLAY <dlt> <source topic>                               one per replayable DLT
#   UNSET <VAR>                                               an env name that is not set
# An unset env name resolves to <VAR>.
plan=$(jq -er '
  def fail($m): error("acls.json: " + $m);
  # Every literal name and every set env value (with its suffix) must be a plain resource name:
  # no spaces, "*", "<" or ">". Only an unset env name becomes the <VAR> placeholder, which
  # every mode but print refuses.
  def checked: if test("^[A-Za-z0-9._-]+$") and (test("^[.]+$") | not) then . else fail("bad name " + tojson) end;
  def resolve:
    if type == "string" then checked
    elif type == "object" and (.env | type) == "string" and (.env | test("^[A-Z][A-Z0-9_]*$")) and
      ((.suffix // "") | type) == "string" then
      (.suffix // "") as $suffix | ($ENV[.env] // "") as $v |
      if $v == "" then "<" + .env + ">" + ($suffix | if . == "" then . else checked end)
      else ($v + $suffix | checked) end
    else fail("bad name " + tojson) end;
  .principals as $p |
  (if .dltReplay == false then {} else .dltReplay end) as $r |
  (if ($p | type) != "object" or ($p | length) == 0 then fail("no principals") else . end) |
  (if all($p[]; type == "string" and test("^User:[A-Za-z0-9._-]+$")) then . else fail("bad principal") end) |
  (if ([$p[]] | length) != ([$p[]] | unique | length) then fail("principals must be distinct") else . end) |
  def principal: ($p[.] // fail("unknown principal " + tostring));
  def service: if . == $r.principal then fail($r.principal + " must not be a producer or consumer") else principal end;
  (if (.topics | type) != "array" or (.topics | length) == 0 then fail("no topics") else . end) |
  [.topics[] | .name | resolve] as $names |
  (if ($names | length) != ($names | unique | length) then fail("duplicate topic") else . end) |
  (if any(.topics[].consumers[]? | select(has("deadLetter")) | .deadLetter | resolve; IN($names[]))
   then fail("a dead letter topic must not be a declared topic") else . end) |
  [ .topics[] | (.name | resolve) as $t |
    ((.producers // fail("no producers for " + $t))[] | service as $who | ("Write", "Describe") |
      ["ACL", $who, "--topic", $t, .]),
    ((.consumers // fail("no consumers list for " + $t))[] | (.principal | service) as $who |
      (("Read", "Describe") | ["ACL", $who, "--topic", $t, .]),
      ["ACL", $who, "--group", (.group | resolve), "Read"],
      ["CONSUMER", $who, $t, (.group | resolve)],
      (if has("deadLetter") then (.deadLetter | resolve) as $d | ("Write", "Describe") | ["ACL", $who, "--topic", $d, .]
       else empty end))
  ] as $service_rows |
  (if .dltReplay == false then [] else
    ($r.principal | principal) as $replayer |
    [ $r.deadLetters[] as $dlt |
      [.topics[] | select(any(.consumers[]; has("deadLetter") and (.deadLetter | resolve) == $dlt)) | .name | resolve] |
      if length != 1 then fail("replay DLT must belong to exactly one topic: " + $dlt) else .[0] end |
      ["REPLAY", $dlt, .], ["ACL", $replayer, "--topic", $dlt, "Read"], ["ACL", $replayer, "--topic", ., "Write"]
    ] as $replay_rows |
    $replay_rows + [["ACL", $replayer, "--group", ($r.group | resolve), "Read"]]
  end) as $ops_rows |
  ($service_rows + $ops_rows) as $rows |
  ($rows | unique[] | @tsv),
  ([.. | objects | select(has("env")) | .env | select(($ENV[.] // "") == "")] | unique[] | ["UNSET", .] | @tsv)
' "$acls_file")

unset_vars=$(awk -F'\t' '$1 == "UNSET" { print $2 }' <<<"$plan" | paste -sd' ' -)
if [[ -n $unset_vars ]]; then
  if [[ $mode == print ]]; then
    printf 'Not set, shown as <VAR>: %s\n' "$unset_vars" >&2
  else
    printf 'Set every declared name before --%s: %s\n' "$mode" "$unset_vars" >&2
    exit 1
  fi
fi

kafka_acls() { # ARGS...: kafka-acls.sh as the admin client inside the container
  timeout 90 docker exec "$container" /opt/kafka/bin/kafka-acls.sh \
    --bootstrap-server "$bootstrap" --command-config "$command_config" "$@"
}

case $mode in
  print)
    awk -F'\t' '$1 == "ACL" {
      printf "--add --allow-principal %s --allow-host * --operation %s %s %s --resource-pattern-type literal\n", $2, $5, $3, $4
    }' <<<"$plan"
    ;;
  plan)
    grep -v '^UNSET' <<<"$plan"
    ;;
  apply | remove)
    # One kafka-acls.sh call per principal, resource type and operation set; each call names every
    # resource of that kind, so a few calls cover the whole declaration.
    batches=$(awk -F'\t' '$1 == "ACL" { ops[$2 "\t" $3 "\t" $4] = ops[$2 "\t" $3 "\t" $4] "," $5 }
      END { for (k in ops) { split(k, f, "\t"); b[f[1] "\t" f[2] "\t" substr(ops[k], 2)] = b[f[1] "\t" f[2] "\t" substr(ops[k], 2)] " " f[3] }
            for (k in b) print k "\t" substr(b[k], 2) }' <<<"$plan" | sort)
    run_batch() { # PRINCIPAL FLAG OPERATIONS NAMES
      local principal=$1 flag=$2 operations=$3 names=$4 op resource
      local -a args=() ops resources
      IFS=, read -ra ops <<<"$operations"
      for op in "${ops[@]}"; do args+=(--operation "$op"); done
      read -ra resources <<<"$names"
      for resource in "${resources[@]}"; do args+=("$flag" "$resource"); done
      if [[ $mode == apply ]]; then
        kafka_acls --add --allow-principal "$principal" --allow-host '*' "${args[@]}" --resource-pattern-type literal >/dev/null
      else
        kafka_acls --remove --force --allow-principal "$principal" --allow-host '*' "${args[@]}" --resource-pattern-type literal >/dev/null
      fi
      for resource in "${resources[@]}"; do
        printf '%s %s %s %s %s\n' "${mode^^}D" "$principal" "${operations}" "${flag#--}" "$resource"
      done
    }
    pids=()
    while IFS=$'\t' read -r principal flag operations names; do
      if (( parallel == 1 )); then
        run_batch "$principal" "$flag" "$operations" "$names"
        continue
      fi
      while (( $(jobs -rp | wc -l) >= parallel )); do sleep 0.1; done
      run_batch "$principal" "$flag" "$operations" "$names" &
      pids+=($!)
    done <<<"$batches"
    failed=0
    for pid in "${pids[@]}"; do wait "$pid" || failed=$((failed + 1)); done
    (( failed == 0 )) || { printf -- '--%s: %s kafka-acls.sh calls failed.\n' "$mode" "$failed" >&2; exit 1; }
    ;;
  verify)
    export LC_ALL=C # one collation for sort and comm
    work=$(umask 077 && mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    # Normalized form: TYPE<TAB>PATTERN<TAB>name<TAB>principal<TAB>host<TAB>OPERATION<TAB>PERMISSION
    awk -F'\t' '$1 == "ACL" { t = ($3 == "--topic") ? "TOPIC" : "GROUP"
      printf "%s\tLITERAL\t%s\t%s\t*\t%s\tALLOW\n", t, $4, $2, toupper($5) }' <<<"$plan" | sort -u >"$work/declared"
    kafka_acls --list >"$work/list"
    awk '
      /ResourcePattern\(/ {
        s = $0; sub(/.*ResourcePattern\(/, "", s); sub(/\).*/, "", s)
        n = split(s, kv, ", "); for (i = 1; i <= n; i++) { split(kv[i], p, "="); r[p[1]] = substr(kv[i], length(p[1]) + 2) }
        type = r["resourceType"]; name = r["name"]; pattern = r["patternType"]; next
      }
      /\(principal=/ {
        s = $0; sub(/^[ \t]*\(/, "", s); sub(/\)[ \t]*$/, "", s)
        n = split(s, kv, ", "); for (i = 1; i <= n; i++) { split(kv[i], p, "="); a[p[1]] = substr(kv[i], length(p[1]) + 2) }
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", type, pattern, name, a["principal"], a["host"], a["operation"], a["permissionType"]
      }' "$work/list" | sort -u >"$work/actual"
    missing=$(comm -23 "$work/declared" "$work/actual")
    extra=$(comm -13 "$work/declared" "$work/actual")
    [[ -z $missing ]] || awk '{ print "MISSING " $0 }' <<<"$missing"
    [[ -z $extra ]] || awk '{ print "EXTRA " $0 }' <<<"$extra"
    if [[ -n $missing || -n $extra ]]; then
      printf 'ACL verification failed: %s missing, %s not declared.\n' \
        "$(grep -c . <<<"$missing" || true)" "$(grep -c . <<<"$extra" || true)" >&2
      exit 1
    fi
    printf 'VERIFIED %s declared ACLs and nothing else.\n' "$(wc -l <"$work/declared")"
    ;;
esac
