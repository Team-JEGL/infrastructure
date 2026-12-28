#!/usr/bin/env bash
# Exercises scripts/launch-install.sh against a local HTTPS stand-in for GitHub. No containers, no network.
# A curl shim sends every host to the stand-in, so the script under test has no test switch.
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
server=
trap '[[ -z $server ]] || kill "$server" 2>/dev/null || true; rm -rf -- "$work"' EXIT
trap 'echo "Install test failed at line $LINENO: $BASH_COMMAND" >&2; [[ ! -s $work/out ]] || cat "$work/out" >&2' ERR
services=(auth-service user-service notification-service web-bff)
commit=$(printf 'a%.0s' {1..40}) other=$(printf 'b%.0s' {1..40})

mkdir -p "$work/bin" "$work/www" "$work/repo/scripts" "$work/repo/config"
cp scripts/launch-install.sh scripts/launch-release.sh scripts/launch-release-lib.sh "$work/repo/scripts/"
cp -R config/launch "$work/repo/config/"
pins=$work/repo/scripts/launch-revisions.tsv

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=launch-install-test -keyout "$work/tls.key" -out "$work/tls.crt" \
  -addext 'subjectAltName=DNS:github.com,DNS:release-assets.githubusercontent.com,DNS:evil.example.test,DNS:*.example.test' 2>/dev/null
echo ok >"$work/mode"
: >"$work/requests"
python3 scripts/launch-install-test.py "$work" 9>&- &
server=$!
for _ in {1..100}; do [[ -s $work/port ]] && break; sleep 0.1; done
[[ -s $work/port ]]

# Later options win in curl, so TEST_MAX_TIME only shortens a limit that the script has set itself.
cat >"$work/bin/curl" <<SHIM
#!/bin/bash
[[ \$1 == -q ]] || { echo 'curl may read a curlrc' >&2; exit 90; }
for option in --max-time --max-filesize --connect-timeout --proto; do
  [[ " \$* " == *" \$option "* ]] || { echo "curl runs without \$option" >&2; exit 90; }
done
[[ " \$* " != *' --location '* && " \$* " != *' -L '* ]] || { echo 'curl follows redirects itself' >&2; exit 90; }
exec $(command -v curl) "\$@" --noproxy '*' --cacert "$work/tls.crt" --connect-to "::127.0.0.1:$(cat "$work/port")" \${TEST_MAX_TIME:+--max-time "\$TEST_MAX_TIME"}
SHIM
# The stack jobs in CI compile the real probes. Here the JARs hold no Kafka client.
cat >"$work/bin/javac" <<'SHIM'
#!/bin/bash
while (($# > 1)); do [[ $1 != -d ]] || dir=$2; shift; done
name=${1##*/}
echo compiled >"$dir/${name%.java}.class"
SHIM
chmod +x "$work"/bin/*
export PATH="$work/bin:$PATH"

publish() { # SERVICE VERSION: consistent release files
  local dir=$work/www/$1/v$2 digest
  mkdir -p "$dir"
  python3 - "$dir/$1.jar" <<'PY'
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as jar:
    jar.writestr("BOOT-INF/lib/kafka-clients-0.jar", os.urandom(100000))
PY
  digest=$(sha256sum <"$dir/$1.jar")
  metadata "$1" "$2" "$2" "$commit" "${digest%% *}"
}
metadata() { # SERVICE TAG VERSION COMMIT SHA256
  local dir=$work/www/$1/v$2
  printf '%s  %s.jar\n' "$5" "$1" >"$dir/$1.jar.sha256"
  jq -n --arg service "$1" --arg version "$3" --arg commit "$4" --arg sha256 "$5" '$ARGS.named' >"$dir/$1.release.json"
}
pin() { # VERSION: pins every service to the published files
  local service digest
  for service in "${services[@]}"; do
    digest=$(sha256sum <"$work/www/$service/v$1/$service.jar")
    echo "$service $commit $1 ${digest%% *}"
  done >"$pins"
}
run() { bash "$work/repo/scripts/launch-install.sh" "$@" >"$work/out" 2>&1; }
refuse() { # MESSAGE COMMAND...
  local message=$1
  shift
  if run "$@"; then echo "Accepted: $*" >&2; return 1; fi
  grep -Fq -- "$message" "$work/out"
}
# A failed installation creates no release and stores nothing for web-bff, the service that is broken.
broken() { # MESSAGE
  refuse "$1" install "$work/store" "$work/failed"
  [[ ! -e $work/failed && ! -e $work/store/web-bff/v1.0.0 ]]
  [[ -z $(find "$work" -maxdepth 2 \( -name '.incoming.*' -o -name '.launch-release.*' \)) ]]
  if grep -F sig=temporary "$work/out"; then echo 'The signed address was printed' >&2; return 1; fi
}
fault() { # MODE FILE MESSAGE
  echo "$1 $2" >"$work/mode"
  broken "$3"
  echo ok >"$work/mode"
}

# The committed pins have the right form, whether or not a release exists.
bash -c 'set -euo pipefail; source scripts/launch-release-lib.sh; launch_pins scripts/launch-revisions.tsv'

for service in "${services[@]}"; do publish "$service" 1.0.0; publish "$service" 1.1.0; done

# No release: refuse before any request, also when only one service lacks it.
printf '%s\n' "${services[@]}" | sed "s/\$/ $commit unreleased unreleased/" >"$pins"
broken 'No release is pinned for: auth-service user-service notification-service web-bff'
pin 1.0.0
cp "$pins" "$work/pins-1.0.0"
sed -i "s/^web-bff .*/web-bff $commit unreleased unreleased/" "$pins"
broken 'No release is pinned for: web-bff.'
[[ ! -s $work/requests && ! -e $work/store ]]

# Malformed pins.
digest=$(printf 'c%.0s' {1..64})
for line in "web-bff $commit" "web-bff $commit 1.0.0 unreleased" "web-bff $commit unreleased $digest" "web-bff $commit v1.0.0 $digest" \
  "web-bff $commit 1.0 $digest" "web-bff $commit 01.0.0 $digest" "web-bff $commit ../1.0.0 $digest" "web-bff $commit 1.0.0 ${digest}c" \
  "web-bff abc 1.0.0 $digest" "web-bff $commit 1.0.0 $digest more"; do
  sed "s|^web-bff .*|$line|" "$work/pins-1.0.0" >"$pins"
  broken 'Invalid pin for web-bff'
done
sed '/^web-bff/d' "$work/pins-1.0.0" >"$pins"; broken 'No pin for web-bff'
sed 's/^web-bff/user-service/' "$work/pins-1.0.0" >"$pins"; broken 'Unknown or repeated service'
sed 's/^web-bff/other/' "$work/pins-1.0.0" >"$pins"; broken 'Unknown or repeated service'
[[ ! -s $work/requests ]]
cp "$work/pins-1.0.0" "$pins"

# Transfer faults.
fault other-host web-bff.jar 'redirect to a host that is not allowed: https://evil.example.test'
fault lookalike web-bff.jar 'redirect to a host that is not allowed'
fault userinfo web-bff.jar 'redirect to a host that is not allowed'
fault plain-http web-bff.jar 'redirect to a host that is not allowed: http://'
fault second-redirect web-bff.jar 'expected the file, got HTTP 302'
fault error web-bff.jar 'expected the file, got HTTP 503'
fault truncated web-bff.jar 'web-bff v1.0.0 web-bff.jar: download failed (curl 18)'
fault huge web-bff.jar 'web-bff v1.0.0 web-bff.jar: download failed (curl 63)'
fault endless web-bff.release.json 'web-bff v1.0.0 web-bff.release.json: download failed (curl 63)'
export TEST_MAX_TIME=2
fault slow web-bff.jar 'web-bff v1.0.0 web-bff.jar: download failed (curl 28)'
unset TEST_MAX_TIME
if grep -E 'example[.]test|CREDENTIALS' "$work/requests"; then echo 'Unexpected request' >&2; exit 1; fi

# Published files that disagree with the pins.
www=$work/www/web-bff
cp -R "$www/v1.0.0" "$work/good"
restore() { rm -rf "$www/v1.0.0"; cp -R "$work/good" "$www/v1.0.0"; }
good=$(sha256sum <"$work/good/web-bff.jar"); good=${good%% *}
for file in web-bff.jar web-bff.jar.sha256 web-bff.release.json; do
  rm "$www/v1.0.0/$file"
  broken "web-bff v1.0.0 $file: HTTP 404"
  restore
done
mv "$www/v1.0.0" "$work/hidden"; broken 'HTTP 404, the release or this file is not published'; mv "$work/hidden" "$www/v1.0.0"
echo changed >>"$www/v1.0.0/web-bff.jar"; broken 'web-bff.jar: SHA-256 differs from the pin'
# The replaced JAR and its own files agree with each other. Only the pin shows the change.
changed=$(sha256sum <"$www/v1.0.0/web-bff.jar"); changed=${changed%% *}
metadata web-bff 1.0.0 1.0.0 "$commit" "$changed"; broken 'release.json: sha256 differs from the pin'
metadata web-bff 1.0.0 1.0.0 "$commit" "$good"; broken 'web-bff.jar: SHA-256 differs from the pin'
restore
metadata web-bff 1.0.0 1.0.0 "$other" "$good"; broken 'release.json: commit differs from the pin'
metadata web-bff 1.0.0 1.1.0 "$commit" "$good"; broken 'release.json: version differs from the pin'
metadata web-bff 1.0.0 1.0.0 "$commit" "$good"
echo "$changed  web-bff.jar" >"$www/v1.0.0/web-bff.jar.sha256"; broken 'web-bff.jar.sha256 differs from the pin'
restore
echo '{}' >>"$www/v1.0.0/web-bff.release.json"; broken 'release.json: unexpected content'
echo 'not json' >"$www/v1.0.0/web-bff.release.json"; broken 'release.json: unexpected content'
restore

# Success, with exactly the expected requests. The other services were stored by the attempts above.
: >"$work/requests"
run install "$work/store" "$work/release-1"
diff "$work/requests" - <<'REQUESTS'
github.com /Team-JEGL/web-bff/releases/download/v1.0.0/web-bff.release.json
release-assets.githubusercontent.com /web-bff/v1.0.0/web-bff.release.json
github.com /Team-JEGL/web-bff/releases/download/v1.0.0/web-bff.jar.sha256
release-assets.githubusercontent.com /web-bff/v1.0.0/web-bff.jar.sha256
github.com /Team-JEGL/web-bff/releases/download/v1.0.0/web-bff.jar
release-assets.githubusercontent.com /web-bff/v1.0.0/web-bff.jar
REQUESTS
diff <(find "$work/release-1" -mindepth 1 -printf '%P\n' | LC_ALL=C sort) - <<'FILES'
LaunchHealth.class
LaunchLag.class
auth-service.jar
notification-service.jar
release.env
user-service.jar
web-bff.jar
FILES
[[ $(stat -c %a "$work/release-1" "$work/release-1/web-bff.jar" "$work/release-1/release.env" | paste -sd ' ') == '755 444 444' ]]
grep -Fxq "LAUNCH_BFF_SHA256=$good" "$work/release-1/release.env"
grep -Fxq "LAUNCH_BFF_REVISION=$commit" "$work/release-1/release.env"
cmp "$work/good/web-bff.jar" "$work/release-1/web-bff.jar"
run verify "$work/release-1"
refuse 'already exists' install "$work/store" "$work/release-1"

# Upgrade, then return: the earlier directory still works, and the earlier pins install without a download.
pin 1.1.0
run install "$work/store" "$work/release-2"
grep -Fxq LAUNCH_BFF_VERSION=1.1.0 "$work/release-2/release.env"
run verify "$work/release-1"
cp "$work/pins-1.0.0" "$pins"
: >"$work/requests"
run install "$work/store" "$work/release-3"
[[ ! -s $work/requests ]]
[[ $(grep -c 'already stored, verified' "$work/out") == 4 ]]
diff -r "$work/release-1" "$work/release-3"

# A damaged probe or an incomplete release.env would only show when the containers start.
for file in LaunchHealth.class LaunchLag.class; do
  cp -R "$work/release-3" "$work/damaged"
  chmod u+w "$work/damaged/$file"
  echo damaged >>"$work/damaged/$file"
  refuse "$file differs from release.env" verify "$work/damaged"
  rm -f "$work/damaged/$file"
  refuse "Could not read $work/damaged/$file" verify "$work/damaged"
  rm -rf "$work/damaged"
done
for field in LAUNCH_AUTH_REVISION LAUNCH_BFF_VERSION LAUNCH_USER_SHA256; do
  cp -R "$work/release-3" "$work/damaged"
  sed -i "/^$field=/d" "$work/damaged/release.env"
  refuse 'release.env has no valid' verify "$work/damaged"
  rm -rf "$work/damaged"
done

# Damage and changed pins are reported, never repaired silently.
sed "s/^web-bff $commit/web-bff $other/" "$work/pins-1.0.0" >"$pins"
refuse 'commit differs from the pin' install "$work/store" "$work/failed"
cp "$work/pins-1.0.0" "$pins"
chmod u+w "$work/store/web-bff/v1.0.0/web-bff.jar" "$work/release-1/web-bff.jar"
echo damaged >>"$work/store/web-bff/v1.0.0/web-bff.jar"
echo damaged >>"$work/release-1/web-bff.jar"
refuse 'web-bff.jar: SHA-256 differs from the pin' install "$work/store" "$work/failed"
refuse 'web-bff.jar: SHA-256 differs from the pin' verify "$work/release-1"
[[ ! -e $work/failed && ! -s $work/requests ]]
exec 8>"$work/store/.lock"
flock 8
refuse 'Another installation is running' install "$work/store" "$work/failed"
exec 8>&-

# Source builds stay in CI, and their directories are not accepted as an installation.
mkdir "$work/built"
cp "$work"/www/*/v1.0.0/*.jar "$work/built/"
if env -u GITHUB_ACTIONS bash "$work/repo/scripts/launch-release.sh" "$work/built" >"$work/out" 2>&1; then exit 1; fi
grep -Fq 'GitHub Actions only' "$work/out"
GITHUB_ACTIONS=true bash "$work/repo/scripts/launch-release.sh" "$work/built" >"$work/out" 2>&1
refuse 'was not installed from published releases' verify "$work/built"
echo 'Release installation checks passed'
