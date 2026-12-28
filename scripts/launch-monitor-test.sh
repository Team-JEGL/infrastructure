#!/usr/bin/env bash
# No containers. Optionally save the exact inbox query for the flow check.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export PATH="$work:$PATH"
cat >"$work/docker" <<'MOCK'
#!/usr/bin/env bash
  case ${!#} in
    *'FROM delivery_inbox '*)
      if [[ -n ${query_file:-} ]]; then printf '%s' "${!#}" >"$query_file"; fi
      echo "$inbox" ;;
    SELECT*) echo '0|0' ;;
    [0-9]*) printf 'dlt.test 1 500 %s\n' "$recent"; printf 'user-service-test 0 0 0\n%.0s' {1..10} ;;
    *) exit 1 ;;
  esac
MOCK
chmod +x "$work/docker"
export query_file=${1-} recent=0 inbox='1|500|0|0|0|0|1'
export MAX_PENDING=1 MAX_AGE_SECONDS=120 DLT_WINDOW_SECONDS=120
expect() {
  local status=0
  bash scripts/launch-monitor.sh pg kafka admin >/dev/null || status=$?
  [[ $status == "$1" ]]
}
expect 0
recent=1 expect 1
inbox='1|500|0|0|0|1|1' expect 1
inbox='1|120|0|1|120|0|0' expect 0
inbox='1|121|0|1|121|0|0' expect 1
inbox='2|1|0|2|1|0|0' expect 1
for invalid in '' 0 119 -1 0120 1.5 abc 1000000000; do
  DLT_WINDOW_SECONDS=$invalid expect 2 2>/dev/null
done
