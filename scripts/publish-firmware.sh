#!/usr/bin/env bash
# Copies one CrossMono release into firmware/<tag>/, points manifest.json (a final release) or
# manifest-rc.json (a release candidate) at it, and removes the firmware folders that neither manifest uses
# now or used before this run. Pages and its CDN cache files for 10 minutes, so a cached old manifest can still
# point at the previous folders; they go on the next run.
# It also writes ota/candidate.json, the candidate channel that devices read with Release Candidates on
# (nandanito/crossmono ADR 0016): the candidate while one is out, otherwise the final release.
#
# Usage, from the site root: scripts/publish-firmware.sh [--withdraw-candidate] <tag> <dir>
# --withdraw-candidate takes the test build off the page and the channel; <tag> must be the current stable release,
# which the channel then names again. It is safe to run again.
# <dir> holds the release assets crossmono-<tag>-papermono-full.bin, manifest.json,
# crossmono-<tag>-LICENSE.txt (every licence of the image, linked from the page), the OTA image
# crossmono-<tag>-papermono.bin (only its size is used; devices download it from the GitHub release) and SHA256SUMS.
# The publish-firmware workflow downloads them, runs this script, and commits the result.
set -euo pipefail

die() {
  echo "error: $*" >&2
  exit 1
}

withdraw=0
if [ "${1:-}" = --withdraw-candidate ]; then
  withdraw=1
  shift
fi
[ $# -eq 2 ] || die "usage: scripts/publish-firmware.sh [--withdraw-candidate] <tag> <dir>"
tag=$1
src=$2

# The firmware's tag rule (scripts/mono/package_release.py in nandanito/crossmono).
tag_re='^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$'
[[ $tag =~ $tag_re ]] || die "not a CrossMono tag: $tag"
[ -f index.html ] || die "run this from the site root"
[ -d firmware ] || die "run this from the site root"

full="crossmono-$tag-papermono-full.bin"
license="crossmono-$tag-LICENSE.txt"
ota="crossmono-$tag-papermono.bin"
for name in "$full" manifest.json "$license" "$ota" SHA256SUMS; do
  [ -f "$src/$name" ] || die "missing $src/$name"
done

# SHA256SUMS also lists the ELF, which the site does not need.
sums=$(awk -v a="$full" -v b=manifest.json -v c="$license" -v d="$ota" \
  '$2 == a || $2 == b || $2 == c || $2 == d' "$src/SHA256SUMS")
[ "$(printf '%s\n' "$sums" | grep -c .)" -eq 4 ] ||
  die "SHA256SUMS must list $full, manifest.json, $license and $ota once each"
if command -v sha256sum >/dev/null; then
  sha256=(sha256sum)
else
  sha256=(shasum -a 256)
fi
(cd "$src" && printf '%s\n' "$sums" | "${sha256[@]}" -c -) || die "checksum mismatch"

jq -e --arg tag "$tag" --arg full "$full" '
  .name == "CrossMono" and .version == $tag
  and (.builds | length) == 1 and .builds[0].chipFamily == "ESP32-S3"
  and .builds[0].parts == [{path: $full, offset: 0}]' "$src/manifest.json" >/dev/null ||
  die "manifest.json is not the one-part manifest for $tag"

placeholder='{"name": "CrossMono", "version": "", "builds": []}'
version_of() { jq -r '.version // ""' "$1"; }
base_of() { printf '%s\n' "${1%%-rc.*}"; }
# True when version $1 <= $2. Only for two x.y.z values or two candidates: sort -V puts x.y.z before
# x.y.z-rc.N, the reverse of SemVer, so never pass one of each.
not_after() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; }

stable=$(version_of manifest.json)
candidate=$(version_of manifest-rc.json)
previous_stable=$stable
previous_candidate=$candidate

# A withdrawal with no test build left republishes the stable release, so a run whose deploy failed can be repeated.
if [ "$withdraw" = 1 ]; then
  [ "$tag" = "$stable" ] || die "--withdraw-candidate needs the current stable release ($stable), not $tag"
fi

if [[ $tag == *-rc.* ]]; then
  # A test build must be newer than the stable release, or the page would offer an older version.
  if [ -n "$stable" ] && not_after "$(base_of "$tag")" "$stable"; then
    die "$tag is not newer than the stable release $stable"
  fi
  if [ -n "$candidate" ] && ! not_after "$candidate" "$tag"; then
    echo "::warning::The test build goes back from $candidate to $tag."
  fi
  target=manifest-rc.json
else
  if [ -n "$stable" ] && ! not_after "$stable" "$tag"; then
    echo "::warning::The stable release goes back from $stable to $tag."
  fi
  target=manifest.json
fi

dest="firmware/$tag"
rm -rf "$dest"
mkdir -p "$dest"
cp "$src/$full" "$src/manifest.json" "$src/$license" "$src/SHA256SUMS" "$dest/"

# The part path in the release manifest is relative to it; from the site root it is under $dest.
# Each manifest is written to a temporary file first, so a failed jq leaves the old one in place.
jq --arg path "$dest/$full" '.builds[0].parts[0].path = $path' "$dest/manifest.json" >"$target.tmp"
mv "$target.tmp" "$target"

# A final release replaces its own candidates and older ones; a candidate for a later version stays, unless it is
# withdrawn.
if [ "$target" = manifest.json ] && [ -n "$candidate" ] &&
  { [ "$withdraw" = 1 ] || not_after "$(base_of "$candidate")" "$tag"; }; then
  jq -n "$placeholder" >manifest-rc.json.tmp
  mv manifest-rc.json.tmp manifest-rc.json
fi

stable=$(version_of manifest.json)
candidate=$(version_of manifest-rc.json)

# The channel names this release when it is the candidate, or a final release with no later candidate out.
# A final release for an older line leaves a later candidate on the channel. The file has the fields of a GitHub
# release that the firmware's ReleaseJsonParser reads; the image is downloaded from the GitHub release.
# tag_name must come before assets: the firmware picks its asset name once it has read the tag.
if [ "$target" = manifest-rc.json ] || [ -z "$candidate" ]; then
  mkdir -p ota
  size=$(wc -c <"$src/$ota" | tr -d ' ')
  jq -n --arg tag "$tag" --arg name "$ota" --argjson size "$size" \
    --arg url "https://github.com/nandanito/crossmono/releases/download/$tag/$ota" \
    '{tag_name: $tag, assets: [{name: $name, browser_download_url: $url, size: $size}]}' >ota/candidate.json.tmp
  mv ota/candidate.json.tmp ota/candidate.json
  echo "candidate channel: $tag"
fi

# Publishing the same tag again changes no manifest, so it must not retire the previous folders early.
if [ "$stable" = "$previous_stable" ] && [ "$candidate" = "$previous_candidate" ]; then
  echo "stable: ${stable:-none}, test build: ${candidate:-none} (unchanged, nothing pruned)"
  exit 0
fi
for dir in firmware/*/; do
  name=$(basename "$dir")
  [[ $name =~ $tag_re ]] || continue
  case "$name" in
    "$stable" | "$candidate" | "$previous_stable" | "$previous_candidate") ;;
    *)
      echo "removing $dir"
      rm -rf "$dir"
      ;;
  esac
done

echo "stable: ${stable:-none}, test build: ${candidate:-none}"
