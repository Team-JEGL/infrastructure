#!/usr/bin/env bash
# CI only. Prepares a directory of boot JARs that scripts/resource-build.sh built from the commits in
# scripts/launch-revisions.tsv. Production installs published releases with scripts/launch-install.sh.
# Each container verifies its JAR against the recorded SHA-256 on every start.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true ]] ||
  { echo 'Source builds are for GitHub Actions only. Use scripts/launch-install.sh.' >&2; exit 2; }
dir=$(realpath -- "${1:?Supply the directory with the boot JARs}")
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/launch-release-lib.sh
source "$root/scripts/launch-release-lib.sh"
launch_pins "$root/scripts/launch-revisions.tsv"
for service in "${launch_services[@]}"; do
  digest=$(sha256sum <"$dir/$service.jar")
  pin_version[$service]=source-build pin_sha256[$service]=${digest%% *}
done
chmod 0444 "$dir"/*.jar
launch_release_files "$dir" source-build "$root"
cat "$dir/release.env"
