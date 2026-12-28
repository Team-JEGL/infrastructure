#!/usr/bin/env bash
# Pins a directory of boot JARs built by scripts/resource-build.sh from scripts/launch-revisions.tsv.
# Compiles the health probe and writes release.env, which compose.launch.yaml requires. Each
# container verifies its JAR against the recorded SHA-256 on every start.
set -euo pipefail
dir=$(realpath -- "${1:?Supply the directory with the boot JARs}")
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
declare -A names=([auth-service]=AUTH [user-service]=USER [notification-service]=NOTIFICATION [web-bff]=BFF)

javac --release 21 -d "$dir" "$root/config/launch/LaunchHealth.java"
clients=$(mktemp --suffix=.jar)
trap 'rm -f -- "$clients"' EXIT
unzip -p "$dir/auth-service.jar" "BOOT-INF/lib/kafka-clients-*.jar" >"$clients"
javac --release 17 -cp "$clients" -d "$dir" "$root/config/launch/LaunchLag.java"
chmod 0444 "$dir/LaunchLag.class"
rm -f -- "$clients"
tmp=$(mktemp -- "$dir/release.env.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
while read -r service revision; do
  [[ -n ${names[$service]:-} && $revision =~ ^[0-9a-f]{40}$ ]]
  digest=$(sha256sum -- "$dir/$service.jar")
  printf 'LAUNCH_%s_REVISION=%s\nLAUNCH_%s_SHA256=%s\n' \
    "${names[$service]}" "$revision" "${names[$service]}" "${digest%% *}" >>"$tmp"
  unset "names[$service]"
done <"$root/scripts/launch-revisions.tsv"
[[ ${#names[@]} == 0 ]]
# Readable by the container users, writable by nobody.
chmod 0444 "$dir"/*.jar "$dir/LaunchHealth.class" "$tmp"
mv -fT -- "$tmp" "$dir/release.env"
cat "$dir/release.env"
