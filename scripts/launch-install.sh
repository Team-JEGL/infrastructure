#!/usr/bin/env bash
# Installs the published service JARs that scripts/launch-revisions.tsv pins. See docs/launch-services.md.
#   launch-install.sh install STORE RELEASE  download what STORE lacks, then create the new directory RELEASE
#   launch-install.sh verify RELEASE [COMMIT]  check an installed directory before using it (again)
# `verify` compares RELEASE with the pins and probe sources of this checkout, or of COMMIT, which must
# be part of the history of this checkout. It takes nothing that RELEASE says about itself as proof.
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

# Refuses a path that another account could change or redirect: links, other owners, and write access for
# group or others. Only a parent may be writable when it is sticky, like /tmp.
trusted() { # DIRECTORY, which may not exist yet
  local target path info uid mode
  target=$(realpath -ms -- "$1")
  [[ $target == "$(realpath -m -- "$1")" ]] || fail "$1: symbolic link in the path"
  path=$target
  while true; do
    if [[ -e $path ]]; then
      [[ -d $path ]] || fail "$path is not a directory"
      info=$(stat -c '%u %a' -- "$path")
      uid=${info% *} mode=$((8#${info#* }))
      ((uid == 0 || uid == EUID)) || fail "$path belongs to another user"
      (((mode & 8#022) == 0)) || { [[ $path != "$target" ]] && ((mode & 8#1000)); } || fail "$path is writable by others"
    fi
    [[ $path != / ]] || break
    path=$(dirname -- "$path")
  done
}
# The same for everything inside, where only plain files and directories belong.
trusted_tree() { # DIRECTORY
  local odd
  odd=$(find "$1" \( ! -type f ! -type d -o ! -uid 0 ! -uid "$EUID" -o -perm /022 \) -print -quit) || fail "Could not inspect $1"
  [[ -z $odd ]] || fail "$odd is a link or special file, belongs to another user or is writable by others"
}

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
  local store release parent service target
  local -a unreleased=()
  launch_pins "$root/scripts/launch-revisions.tsv"
  for service in "${launch_services[@]}"; do
    [[ ${pin_version[$service]} != unreleased ]] || unreleased+=("$service")
  done
  [[ ${#unreleased[@]} == 0 ]] || fail "No release is pinned for: ${unreleased[*]}. Nothing was installed."
  trusted "$1"
  trusted "$2"
  store=$(realpath -m -- "$1") release=$(realpath -m -- "$2")
  parent=$(dirname -- "$release")
  [[ ! -e $release ]] || fail "$release already exists. Use a new directory for every release."
  mkdir -p -- "$store" "$parent"
  # Again, because another account could have created them in a sticky parent.
  trusted "$store"
  trusted "$parent"
  trusted_tree "$store"
  # Appending never empties the file. The parent is locked too, because stores can share it.
  exec 9>>"$store/.lock" 8<"$parent"
  { flock -n 9 && flock -n 8; } || fail 'Another installation is running'
  # Left by a killed command. The locks show that none is running.
  rm -rf -- "$store"/.incoming.* "$parent"/.launch-release.*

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

  staging=$(mktemp -d -- "$parent/.launch-release.XXXXXXXX")
  for service in "${launch_services[@]}"; do
    cp -- "$store/$service/v${pin_version[$service]}/$service.jar" "$staging/"
    check_jar "$staging" "$service"
  done
  chmod 0444 "$staging"/*.jar
  launch_release_files "$staging" github-release "$root"
  chmod 0755 "$staging"
  sync -f "$staging"
  mv -T -- "$staging" "$release"
  staging=
  echo "Installed $release"
}

verify_release() { # RELEASE [COMMIT]
  local release source=$root service
  local -a files=(scripts/launch-revisions.tsv config/launch/LaunchHealth.java config/launch/LaunchLag.java)
  trusted "$1"
  release=$(realpath -e -- "$1")
  trusted_tree "$release"
  staging=$(mktemp -d)
  mkdir "$staging/source" "$staging/expected"
  if [[ -n ${2:-} ]]; then
    [[ $2 =~ ^[0-9a-f]{40}$ ]] || fail 'Supply the full 40-character commit SHA'
    git -C "$root" merge-base --is-ancestor "$2" HEAD || fail "$2 is not part of the history of this checkout"
    source=$staging/source
    git -C "$root" archive "$2" -- "${files[@]}" | tar -x -C "$source"
  fi
  launch_pins "$source/scripts/launch-revisions.tsv"
  for service in "${launch_services[@]}"; do
    [[ ${pin_version[$service]} != unreleased ]] || fail "No release is pinned for $service in ${2:-this checkout}"
    check_jar "$release" "$service"
    ln -s -- "$release/$service.jar" "$staging/expected/"
  done
  # Everything else can be made again, so compare the whole directory with a new one.
  launch_release_files "$staging/expected" github-release "$source"
  diff -rq "$staging/expected" "$release" ||
    fail "$release differs from ${2:-this checkout}. After a JDK change, install the same pins to a new directory instead."
  for service in "${launch_services[@]}"; do
    echo "$service v${pin_version[$service]} ${pin_commit[$service]}: verified"
  done
}

case ${1:-} in
  install) install_release "${2:?Supply the store directory}" "${3:?Supply the new release directory}" ;;
  verify) verify_release "${2:?Supply the release directory}" "${3:-}" ;;
  *) fail 'Supply install STORE RELEASE or verify RELEASE [COMMIT]' ;;
esac
