#!/usr/bin/env bash
# Shared by launch-install.sh (production) and launch-release.sh (CI). Source it.
declare -A launch_names=([auth-service]=AUTH [user-service]=USER [notification-service]=NOTIFICATION [web-bff]=BFF)
launch_services=(auth-service user-service notification-service web-bff)
declare -A pin_commit pin_version pin_sha256

# Reads "SERVICE COMMIT VERSION SHA256" lines. Without a published release, VERSION and SHA256 are
# both the word "unreleased".
launch_pins() { # FILE
  local service commit version sha256 rest number='(0|[1-9][0-9]{0,5})'
  while read -r service commit version sha256 rest || [[ -n $service ]]; do
    [[ -n $service && -n ${launch_names[$service]:-} && -z ${pin_commit[$service]:-} ]] ||
      { echo "Unknown or repeated service in $1: '$service'" >&2; return 1; }
    [[ $commit =~ ^[0-9a-f]{40}$ && -z $rest ]] || { echo "Invalid pin for $service in $1" >&2; return 1; }
    [[ $version == unreleased && $sha256 == unreleased ]] ||
      [[ $version =~ ^$number\.$number\.$number$ && $sha256 =~ ^[0-9a-f]{64}$ ]] ||
      { echo "Invalid pin for $service in $1: pin the version (1.2.3) and the SHA-256 together" >&2; return 1; }
    pin_commit[$service]=$commit pin_version[$service]=$version pin_sha256[$service]=$sha256
  done <"$1"
  for service in "${launch_services[@]}"; do
    [[ -n ${pin_commit[$service]:-} ]] || { echo "No pin for $service in $1" >&2; return 1; }
  done
}

# Compiles the health and lag probes next to the JARs and writes release.env from the pin_ arrays.
launch_release_files() { # DIR SOURCE
  local dir=$1 service name root health lag
  root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  javac --release 21 -d "$dir" "$root/config/launch/LaunchHealth.java"
  unzip -p "$dir/auth-service.jar" "BOOT-INF/lib/kafka-clients-*.jar" >"$dir/kafka-clients.tmp.jar"
  javac --release 17 -cp "$dir/kafka-clients.tmp.jar" -d "$dir" "$root/config/launch/LaunchLag.java"
  rm -f -- "$dir/kafka-clients.tmp.jar"
  health=$(sha256sum <"$dir/LaunchHealth.class")
  lag=$(sha256sum <"$dir/LaunchLag.class")
  {
    printf 'LAUNCH_RELEASE_SOURCE=%s\nLAUNCH_HEALTH_SHA256=%s\nLAUNCH_LAG_SHA256=%s\n' "$2" "${health%% *}" "${lag%% *}"
    for service in "${launch_services[@]}"; do
      name=${launch_names[$service]}
      printf 'LAUNCH_%s_REVISION=%s\nLAUNCH_%s_VERSION=%s\nLAUNCH_%s_SHA256=%s\n' "$name" "${pin_commit[$service]}" \
        "$name" "${pin_version[$service]}" "$name" "${pin_sha256[$service]}"
    done
  } >"$dir/release.env.tmp"
  # Readable by the container users, writable by nobody.
  chmod 0444 "$dir"/*.jar "$dir/LaunchHealth.class" "$dir/LaunchLag.class" "$dir/release.env.tmp"
  mv -fT -- "$dir/release.env.tmp" "$dir/release.env"
}
