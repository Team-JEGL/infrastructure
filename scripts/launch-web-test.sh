#!/usr/bin/env bash
# Exercises scripts/launch-web.sh on disposable directories. No containers.
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'echo "Release test failed at line $LINENO: $BASH_COMMAND" >&2' ERR
export LAUNCH_WEB_DIR=$work/web
mkdir "$LAUNCH_WEB_DIR" "$work/bin"
one=$(printf '1%.0s' {1..40}) two=$(printf '2%.0s' {1..40}) three=$(printf '3%.0s' {1..40})
web() { bash scripts/launch-web.sh "$@" >"$work/out" 2>&1; }
refuse() { # MESSAGE COMMAND...
  local message=$1
  shift
  if web "$@"; then echo "Accepted: $*" >&2; return 1; fi
  grep -Fq -- "$message" "$work/out" || { cat "$work/out" >&2; return 1; }
}
serving() { [[ $(cat "$LAUNCH_WEB_DIR/current/index.html") == "$1" ]]; }
build() { # NAME
  mkdir -p "$work/$1/assets"
  echo "$1" >"$work/$1/index.html"
  echo "$1" >"$work/$1/assets/$1.js"
}
build one; build two; build three

refuse 'No earlier release' rollback
web close
[[ -d $LAUNCH_WEB_DIR/current && ! -e $LAUNCH_WEB_DIR/current/.edge-ready ]]
refuse 'full 40-character' add "$work/one" abc
refuse 'full 40-character' switch ../../etc
mkdir "$work/empty"
refuse 'needs index.html' add "$work/empty" "$one"
touch "$work/one/.edge-ready"
refuse 'Hidden or special' add "$work/one" "$one"
rm "$work/one/.edge-ready"
ln -s /etc/passwd "$work/one/assets/link"
refuse 'Hidden or special' add "$work/one" "$one"
rm "$work/one/assets/link"

web add "$work/one" "$one"
refuse 'already exists' add "$work/two" "$one"
refuse 'not approved' switch "$one"
web approve "$one"
web switch "$one"
serving one
# The closed directory is not a release, so there is nothing to return to yet.
refuse 'No earlier release' rollback
web add "$work/two" "$two"
serving one
web approve "$two"
web switch "$two"
serving two
web rollback
serving one
web rollback
serving two

# A failing or killed step leaves the live release alone, and the command works when repeated.
# The shims shadow one tool each.
shim() { # TOOL PATTERN ACTION
  printf '#!/bin/bash\nif [[ "$*" == %s ]]; then %s; fi\nexec %s "$@"\n' "$2" "$3" "$(command -v "$1")" >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}
interrupted() { # COMMAND...
  if PATH="$work/bin:$PATH" web "$@"; then echo "Fault not injected: $*" >&2; return 1; fi
  rm "$work"/bin/*
  serving two
}
# shellcheck disable=SC2016 # Expanded inside the shim.
shim cp '*' 'mkdir -p "${@: -1}"; echo partial >"${@: -1}/index.html"; exit 1'
interrupted add "$work/three" "$three"
# shellcheck disable=SC2016
shim cp '*' '/bin/cp "$@"; echo damaged >>"${@: -1}/index.html"; exit 0'
interrupted add "$work/three" "$three"
grep -Fq 'copy differs' "$work/out"
# The build gains a link, or a file becomes one, after the first inspection.
# shellcheck disable=SC2016
shim cp '*' 'ln -s /etc/passwd "${@: -2:1}/assets/link"; /bin/cp "$@"; exit $?'
interrupted add "$work/three" "$three"
grep -Fq 'Link or special file' "$work/out"
rm "$work/three/assets/link"
# shellcheck disable=SC2016
shim cp '*' 'ln -sf /etc/passwd "${@: -2:1}/assets/three.js"; /bin/cp "$@"; exit $?'
interrupted add "$work/three" "$three"
grep -Fq 'Link or special file' "$work/out"
rm "$work/three/assets/three.js"
build three
# shellcheck disable=SC2016
shim cp '*' '/bin/cp "$@"; kill -KILL "$PPID"; exit 0'
interrupted add "$work/three" "$three"
compgen -G "$LAUNCH_WEB_DIR/releases/.incoming.*" >/dev/null
shim mv '*releases/3*' 'exit 1'
interrupted add "$work/three" "$three"
[[ ! -e $LAUNCH_WEB_DIR/releases/$three ]]
web add "$work/three" "$three"
if compgen -G "$LAUNCH_WEB_DIR/releases/.incoming.*" >/dev/null; then exit 1; fi
web approve "$three"
shim mv '*current.new*' 'exit 1'
interrupted switch "$three"
# shellcheck disable=SC2016
shim mv '*current.new*' 'kill -KILL "$PPID"; exit 1'
interrupted switch "$three"
refuse 'No earlier release' rollback
web switch "$three"
serving three
web rollback
serving two

# Links added after approval. `three` is the approved earlier release here.
site=$LAUNCH_WEB_DIR
for link in assets/link link .edge-ready; do
  rm -f "$site/releases/$three/$link"
  ln -s /etc/passwd "$site/releases/$three/$link"
  for attempt in "switch $three" rollback "approve $three"; do
    # shellcheck disable=SC2086 # Command and argument.
    refuse 'Link or special file' $attempt
    serving two
  done
  rm "$site/releases/$three/$link"
done
touch "$site/releases/$three/.edge-ready"
mkfifo "$site/releases/$three/pipe"
refuse 'Link or special file' switch "$three"
rm "$site/releases/$three/pipe"
# The release, its manifest and the directories above them must not be links either.
for path in "releases/$three" "manifests/$three" releases manifests; do
  mv "$site/$path" "$work/moved"
  ln -s "$work/moved" "$site/$path"
  if web switch "$three"; then echo "Accepted a linked $path" >&2; exit 1; fi
  grep -Eq 'not a (directory|regular file|link)' "$work/out"
  serving two
  rm "$site/$path"
  mv "$work/moved" "$site/$path"
done
# The same release works once the links are gone.
web switch "$three"
web rollback
serving two

# Registration and email verification are closed until the operator opens them.
signup_is() { # REGISTRATION EMAIL_VERIFICATION
  web status
  grep -qx "registration $1" "$work/out" && grep -qx "email-verification $2" "$work/out"
}
signup_is closed closed
refuse 'open, verify-only or close' signup
refuse 'open, verify-only or close' signup registration
signup_is closed closed
web signup open
signup_is open open
web signup open
web switch "$three"
web rollback
signup_is open open
web signup verify-only
signup_is closed open
web signup verify-only
web signup open
# Opening the site again after a close leaves registration closed.
web close
signup_is closed open
web rollback
serving two
signup_is closed open
web signup open
web signup close
signup_is closed closed
web signup close
# A link does not count as opened, and is never followed.
ln -s "$work/outside" "$site/.registration-open"
signup_is closed closed
refuse 'must be a regular file' signup open
[[ ! -e $work/outside ]]
web signup close
[[ ! -L $site/.registration-open ]]
signup_is closed closed

web switch "$three"
web rollback
serving two

# Damage found before a switch keeps the live release.
echo damaged >>"$LAUNCH_WEB_DIR/releases/$three/assets/three.js"
refuse 'differs from its manifest' switch "$three"
refuse 'differs from its manifest' rollback
rm "$LAUNCH_WEB_DIR/releases/$one/assets/one.js"
refuse 'differs from its manifest' switch "$one"
serving two

exec 8>"$LAUNCH_WEB_DIR/.lock"
flock 8
refuse 'Another release command' close
exec 8>&-
web close
[[ ! -e $LAUNCH_WEB_DIR/current/.edge-ready ]]
web rollback
serving two

# Readers never see a missing or mixed release while it changes.
web add "$work/three" "$(printf '4%.0s' {1..40})"
web approve "$(printf '4%.0s' {1..40})"
(
  while [[ ! -e $work/stop ]]; do
    page=$(cat "$LAUNCH_WEB_DIR/current/index.html") || exit 1
    [[ $page == two || $page == three ]] || exit 1
  done
) &
reader=$!
web switch "$(printf '4%.0s' {1..40})"
for _ in {1..20}; do web rollback; done
touch "$work/stop"
wait "$reader"
echo 'Static release checks passed'
