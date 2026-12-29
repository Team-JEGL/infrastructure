#!/usr/bin/env bash
# Manages the static site releases that nginx serves from LAUNCH_WEB_DIR. See docs/launch-edge.md.
#   launch-web.sh add DIST REVISION   copy a build next to the live one, without serving it
#   launch-web.sh approve REVISION    mark a reviewed release as servable
#   launch-web.sh switch REVISION     serve it, replacing one link atomically
#   launch-web.sh rollback            serve the release that was live before the last switch
#   launch-web.sh close               answer 503 for the site and the API, and close registration
#   launch-web.sh signup open         accept registrations and email verifications
#   launch-web.sh signup verify-only  accept only email verifications
#   launch-web.sh signup close        accept neither
#   launch-web.sh status
# Every command either completes or leaves `current` as it was.
set -Eeuo pipefail
umask 022
web=$(realpath -e -- "${LAUNCH_WEB_DIR:?Set LAUNCH_WEB_DIR}")
command=${1:?Supply add, approve, switch, rollback, close, signup or status}
fail() { echo "$*" >&2; exit 1; }

cd "$web"
exec 9>.lock
flock -n 9 || fail 'Another release command is running'
directory() { # Creates it when missing. A link could lead out of the site directory.
  [[ -L $1 ]] || mkdir -p -- "$1"
  [[ -d $1 && ! -L $1 ]] || fail "$1 must be a directory, not a link"
}
directory releases
directory manifests
staging=
trap '[[ -z $staging ]] || rm -rf -- "$staging"' EXIT

revision() {
  [[ ${1:-} =~ ^[0-9a-f]{40}$ ]] || fail 'Supply the full 40-character commit SHA'
}
# File names and digests, without the readiness marker.
manifest() {
  (cd "$1" && find . -type f ! -path ./.edge-ready -print0 | sort -z | xargs -0 -r sha256sum --)
}
# The manifest lists regular files only, so refuse links and special files separately.
plain() { # DIRECTORY
  local odd
  [[ -d $1 && ! -L $1 ]] || fail "$1 is not a directory"
  odd=$(find "$1" ! -type f ! -type d -print -quit) || fail "Could not inspect $1"
  [[ -z $odd ]] || fail "Link or special file: $odd"
}
# Detects files that were lost, added or damaged since `add`.
intact() {
  [[ -e releases/$1 && -s manifests/$1 ]] || fail "Release $1 is not installed"
  [[ -f manifests/$1 && ! -L manifests/$1 ]] || fail "The manifest of $1 is not a regular file"
  plain "releases/$1"
  manifest "releases/$1" | cmp -s - "manifests/$1" || fail "Release $1 differs from its manifest"
}
target() { # LINK: the release it names, or nothing
  if [[ -L $1 ]]; then readlink -- "$1"; fi
}
point() { # LINK TARGET
  rm -f -- "$1.new"
  ln -s -- "$2" "$1.new"
  mv -Tf -- "$1.new" "$1"
}
# nginx looks for these files at every request. They are outside the releases, so a switch keeps them.
mark() { # NAME
  [[ ! -L .$1-open && ( ! -e .$1-open || -f .$1-open ) ]] || fail ".$1-open must be a regular file"
  : >".$1-open"
}
unmark() { rm -f -- ".$1-open"; } # NAME
marked() { if [[ -f .$1-open && ! -L .$1-open ]]; then echo open; else echo closed; fi; } # NAME
activate() { # TARGET
  local live
  live=$(target current)
  [[ $live != "$1" ]] || { echo "Already serving $1"; return; }
  # Update `previous` first. If the next step fails, the live release has not changed.
  if [[ -n $live ]]; then point previous "$live"; fi
  point current "$1"
  sync -f .
  echo "Serving $1"
}

case $command in
  add)
    dist=$(realpath -e -- "${2:?Supply the build directory}")
    revision "${3:-}"
    [[ ! -e releases/$3 && ! -L releases/$3 ]] || fail "Release $3 already exists"
    [[ -f $dist/index.html && -d $dist/assets ]] || fail 'The build needs index.html and assets/'
    odd=$(find "$dist" -mindepth 1 \( -name '.*' -o ! -type f ! -type d \) -print -quit)
    [[ -z $odd ]] || fail "Hidden or special file in the build: $odd"
    # Left by an interrupted command. The lock shows that none is running.
    rm -rf -- releases/.incoming.*
    staging=$(mktemp -d -- "releases/.incoming.XXXXXXXX")
    manifest "$dist" >"$staging/manifest"
    cp -R -- "$dist" "$staging/site"
    # The build can change while it is copied.
    plain "$staging/site"
    manifest "$staging/site" | cmp -- - "$staging/manifest" || fail 'The copy differs from the build'
    chmod -R u=rwX,go=rX -- "$staging/site"
    sync -f releases
    mv -Tf -- "$staging/manifest" "manifests/$3"
    mv -T -- "$staging/site" "releases/$3"
    echo "Added $3"
    ;;
  approve)
    revision "${2:-}"
    intact "$2"
    : >"releases/$2/.edge-ready"
    echo "Approved $2"
    ;;
  switch)
    revision "${2:-}"
    intact "$2"
    [[ -f releases/$2/.edge-ready ]] || fail "Release $2 is not approved"
    activate "releases/$2"
    ;;
  rollback)
    last=$(target previous)
    [[ $last == releases/* && $last != "$(target current)" ]] || fail 'No earlier release to return to'
    revision "${last#releases/}"
    intact "${last#releases/}"
    [[ -f $last/.edge-ready ]] || fail "Release ${last#releases/} is not approved"
    activate "$last"
    ;;
  close)
    # Serving the site again must not open registration by itself.
    unmark registration
    directory closed
    [[ -z $(ls -A closed) ]] || fail 'The closed directory must be empty'
    activate closed
    ;;
  signup)
    # Registration opens last and closes first: nobody can register who could not verify.
    case ${2:-} in
      open) mark email-verification; mark registration ;;
      verify-only) unmark registration; mark email-verification ;;
      close) unmark registration; unmark email-verification ;;
      *) fail 'Supply open, verify-only or close' ;;
    esac
    sync -f .
    echo "Registration $(marked registration), email verification $(marked email-verification)"
    ;;
  status)
    printf 'current %s\nprevious %s\n' "$(target current)" "$(target previous)"
    printf 'registration %s\nemail-verification %s\n' "$(marked registration)" "$(marked email-verification)"
    ;;
  *) fail "Unknown command: $command" ;;
esac
