#!/usr/bin/env bash
# Installs the published service JARs that scripts/launch-revisions.tsv pins. See docs/launch-services.md.
#   launch-install.sh install STORE RELEASE  download what STORE lacks, then create the new directory RELEASE
#   launch-install.sh verify RELEASE         check an installed directory before using it (again)
# Nothing is built from source, and no token is used. STORE keeps verified files as SERVICE/vVERSION/.
# Every command either completes or leaves STORE and RELEASE without unverified files.
set -Eeuo pipefail
umask 022
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/launch-release-lib.sh
source "$root/scripts/launch-release-lib.sh"
fail() { echo "launch-install: $*" >&2; exit 1; }
staging=
trap '[[ -z $staging ]] || rm -rf -- "$staging"' EXIT

# -q ignores curlrc files, which could add credentials or follow redirects.
curl=(curl -q --silent --show-error --globoff --proto '=https' --tlsv1.2 --connect-timeout 10)
# GitHub answers a release download with one redirect to its asset host. Follow only that.
fetch() { # SERVICE FILE BYTES SECONDS
  local answer code location status=0 what="$1 v${pin_version[$1]} $2"
  answer=$("${curl[@]}" --max-time 30 --max-filesize 1048576 --output /dev/null --write-out '%{http_code} %{redirect_url}' \
    "https://github.com/Team-JEGL/$1/releases/download/v${pin_version[$1]}/$2") || status=$?
  ((status == 0)) || fail "$what: request failed (curl $status)"
  code=${answer%% *} location=${answer#* }
  [[ $code != 404 ]] || fail "$what: HTTP 404, the release or this file is not published"
  [[ $code == 302 ]] || fail "$what: expected a redirect, got HTTP $code"
  # The query holds a temporary signature, so never print the whole address.
  [[ $location =~ ^https://(release-assets|objects)\.githubusercontent\.com/ ]] ||
    fail "$what: redirect to a host that is not allowed: $(cut -d / -f 1-3 <<<"${location%%\?*}")"
  code=$("${curl[@]}" --max-time "$4" --max-filesize "$3" --output "$staging/$2" --write-out '%{http_code}' "$location") || status=$?
  ((status == 0)) || fail "$what: download failed (curl $status)"
  [[ $code == 200 ]] || fail "$what: expected the file, got HTTP $code"
}

# Both files must repeat what this repository pins. They prove nothing by themselves.
check_metadata() { # DIR SERVICE
  local json=$1/$2.release.json field
  local -A expected=([service]=$2 [version]=${pin_version[$2]} [commit]=${pin_commit[$2]} [sha256]=${pin_sha256[$2]})
  jq -es 'length == 1 and (.[0] | type == "object" and keys == ["commit", "service", "sha256", "version"])' "$json" >/dev/null ||
    fail "$json: unexpected content"
  for field in service version commit sha256; do
    jq -e --arg field "$field" --arg value "${expected[$field]}" '.[$field] == $value' "$json" >/dev/null ||
      fail "$json: $field differs from the pin"
  done
  printf '%s  %s.jar\n' "${pin_sha256[$2]}" "$2" | cmp -s - "$1/$2.jar.sha256" || fail "$1/$2.jar.sha256 differs from the pin"
}
check_jar() { # DIR SERVICE
  local digest
  digest=$(sha256sum <"$1/$2.jar") || fail "Could not read $1/$2.jar"
  [[ ${digest%% *} == "${pin_sha256[$2]}" ]] || fail "$1/$2.jar: SHA-256 differs from the pin"
}

install_release() { # STORE RELEASE
  local store release service target
  local -a unreleased=()
  launch_pins "$root/scripts/launch-revisions.tsv"
  for service in "${launch_services[@]}"; do
    [[ ${pin_version[$service]} != unreleased ]] || unreleased+=("$service")
  done
  [[ ${#unreleased[@]} == 0 ]] || fail "No release is pinned for: ${unreleased[*]}. Nothing was installed."
  release=$(realpath -m -- "$2")
  [[ ! -e $release && ! -L $2 ]] || fail "$release already exists. Use a new directory for every release."
  mkdir -p -- "$1" "$(dirname -- "$release")"
  store=$(realpath -e -- "$1")
  exec 9>"$store/.lock"
  flock -n 9 || fail 'Another installation is running'
  # Left by a killed command. The lock shows that none is running.
  rm -rf -- "$store"/.incoming.*

  for service in "${launch_services[@]}"; do
    target=$store/$service/v${pin_version[$service]}
    if [[ -e $target || -L $target ]]; then
      # A stored file that no longer matches is damage or a changed pin. A person must look at it.
      check_metadata "$target" "$service"
      check_jar "$target" "$service"
      echo "$service v${pin_version[$service]}: already stored, verified"
      continue
    fi
    staging=$(mktemp -d -- "$store/.incoming.XXXXXXXX")
    fetch "$service" "$service.release.json" 4096 30
    fetch "$service" "$service.jar.sha256" 4096 30
    check_metadata "$staging" "$service"
    fetch "$service" "$service.jar" 268435456 900
    check_jar "$staging" "$service"
    chmod 0444 "$staging"/*
    chmod 0755 "$staging"
    mkdir -p -- "$store/$service"
    sync -f "$staging"
    mv -T -- "$staging" "$target"
    staging=
    echo "$service v${pin_version[$service]}: downloaded, verified"
  done

  staging=$(mktemp -d -- "$(dirname -- "$release")/.launch-release.XXXXXXXX")
  for service in "${launch_services[@]}"; do
    cp -- "$store/$service/v${pin_version[$service]}/$service.jar" "$staging/"
    check_jar "$staging" "$service"
  done
  launch_release_files "$staging" github-release
  chmod 0755 "$staging"
  sync -f "$staging"
  mv -T -- "$staging" "$release"
  staging=
  echo "Installed $release"
}

verify_release() { # RELEASE
  local release service name file digest number='(0|[1-9][0-9]{0,5})'
  release=$(realpath -e -- "$1")
  [[ -f $release/release.env ]] || fail "$release/release.env is missing"
  grep -Fxq 'LAUNCH_RELEASE_SOURCE=github-release' "$release/release.env" || fail "$release was not installed from published releases"
  value() { sed -n "s/^LAUNCH_${name}_$1=//p" "$release/release.env"; }
  for name in HEALTH LAG; do
    file=LaunchHealth.class
    [[ $name == HEALTH ]] || file=LaunchLag.class
    digest=$(sha256sum <"$release/$file") || fail "Could not read $release/$file"
    [[ ${digest%% *} == "$(value SHA256)" ]] || fail "$release/$file differs from release.env"
  done
  for service in "${launch_services[@]}"; do
    name=${launch_names[$service]}
    [[ $(value REVISION) =~ ^[0-9a-f]{40}$ && $(value VERSION) =~ ^$number\.$number\.$number$ ]] ||
      fail "$release/release.env has no valid revision and version for $service"
    pin_sha256[$service]=$(value SHA256)
    [[ ${pin_sha256[$service]} =~ ^[0-9a-f]{64}$ ]] || fail "$release/release.env has no valid digest for $service"
    check_jar "$release" "$service"
    echo "$service v$(value VERSION) $(value REVISION): verified"
  done
}

case ${1:-} in
  install) install_release "${2:?Supply the store directory}" "${3:?Supply the new release directory}" ;;
  verify) verify_release "${2:?Supply the release directory}" ;;
  *) fail 'Supply install STORE RELEASE or verify RELEASE' ;;
esac
