#!/usr/bin/env bash
set -euo pipefail

V="${1:?usage: scripts/bump-version.sh X.Y.Z}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Error: '$V' is not semver X.Y.Z" >&2; exit 1; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 1. Cargo.toml ([workspace.package] version)
perl -0pi -e "s/(\[workspace\.package\][^\[]*?\nversion\s*=\s*\")[^\"]+/\${1}$V/" "$ROOT/Cargo.toml"

# 2. Resources/Info.plist (CFBundleShortVersionString + increment CFBundleVersion)
PLIST="$ROOT/Resources/Info.plist"
CURRENT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
NEXT_BUILD="$((CURRENT_BUILD + 1))"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $V" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEXT_BUILD" "$PLIST"

# 3. Packaging/homebrew/kestrel.rb template version
sed -i '' -E "s/^([[:space:]]*version \")[^\"]+(\")/\1${V}\2/" "$ROOT/Packaging/homebrew/kestrel.rb"

# 4. Refresh Cargo.lock
(cd "$ROOT" && cargo check --workspace --quiet)

# 5. Verify all manifests match
CARGO_V="$(awk -F'"' '/^\[workspace\.package\]/{p=1;next} /^\[/{p=0} p&&/^version *=/{print $2; exit}' "$ROOT/Cargo.toml")"
PLIST_V="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
[[ "$CARGO_V" == "$V" ]] || { echo "Error: Cargo.toml=$CARGO_V != $V" >&2; exit 1; }
[[ "$PLIST_V" == "$V" ]] || { echo "Error: Info.plist=$PLIST_V != $V" >&2; exit 1; }
grep -qE "^[[:space:]]*version \"${V}\"$" "$ROOT/Packaging/homebrew/kestrel.rb" || { echo "Error: kestrel.rb not bumped" >&2; exit 1; }

echo "Bumped Kestrel to v${V} (CFBundleVersion=${NEXT_BUILD})"
