#!/usr/bin/env bash
# Publish the images built by one run to a GitHub release of another repository.
#
# Required environment:
#   PUBLISH_TOKEN  token with contents:read/write on PUBLISH_REPO (passed as a secret)
#   WORK           build work directory (out/<device>/<profile>/<defconfig>)
# Optional:
#   PUBLISH_REPO   owner/name of the destination repository (default: Khronos-jh/MacOS27-OPD2404)
#   RUN_ID         run identifier used in the tag name (default: UTC timestamp)
#   RUN_URL        link to the workflow run, recorded in the release notes
#   UNIQUE_CHIP_ID platform seed that was compiled into this kernel
#
# The release is created as a draft and published only after every asset is uploaded.
# GitHub limits one release asset to 2 GiB, so userdata-root.img is uploaded in 1900 MiB parts and
# the parts are streamed through one scratch file at a time to keep the extra disk use bounded.
set -eu
set -o pipefail 2>/dev/null || true

: "${PUBLISH_TOKEN:?PUBLISH_TOKEN is required}"
: "${WORK:?WORK is required}"
PUBLISH_REPO="${PUBLISH_REPO:-Khronos-jh/MacOS27-OPD2404}"
RUN_ID="${RUN_ID:-$(date -u +%Y%m%d%H%M%S)}"
RUN_URL="${RUN_URL:-https://github.com/${GITHUB_REPOSITORY:-Khronos-jh/UniXNU}/actions/runs/${RUN_ID}}"
UNIQUE_CHIP_ID="${UNIQUE_CHIP_ID:-}"

api=https://api.github.com
upload=https://uploads.github.com
part_mib="${PUBLISH_PART_MIB:-1900}"

body_file=$(mktemp)
resp_file=$(mktemp)
chunk_file=$(mktemp)
manifest_file=$(mktemp)
trap 'rm -f "$body_file" "$resp_file" "$chunk_file" "$manifest_file"' EXIT

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}
size_of() { wc -c < "$1" | tr -d ' '; }

tag="opd2404-macos27-run-${RUN_ID}"
kernel="$WORK/kernel/kernel.macho"
payload="$WORK/payload/payload.img"
boot="$WORK/boot/boot.img"
userdata="$WORK/userdata/userdata-root.img"
seed="$WORK/runtime/data.dbr"

echo "publish: preparing release $tag in $PUBLISH_REPO"

# --- checksums of the whole files -------------------------------------------
kernel_sha=""; payload_sha=""; boot_sha=""; userdata_sha=""; seed_sha=""
if [[ -f "$kernel" ]]; then kernel_sha=$(sha256 "$kernel"); fi
if [[ -f "$boot" ]]; then boot_sha=$(sha256 "$boot"); fi
if [[ -f "$payload" ]]; then payload_sha=$(sha256 "$payload"); fi
if [[ -f "$userdata" ]]; then userdata_sha=$(sha256 "$userdata"); fi
if [[ -f "$seed" ]]; then seed_sha=$(sha256 "$seed"); fi

if [[ -z "$kernel_sha" && -z "$payload_sha" && -z "$boot_sha" && -z "$userdata_sha" ]]; then
  echo "publish: nothing to publish under $WORK" >&2
  exit 1
fi

# --- release notes -----------------------------------------------------------
{
  echo "OnePlus Pad Pro (OPD2404) - macOS 27 (26C62), run ${RUN_ID}"
  echo
  echo "- workflow run: ${RUN_URL}"
  echo "- platform seed (unique_chip_id): \`${UNIQUE_CHIP_ID:-not set}\`"
  echo
  echo "| File | Size (bytes) | SHA-256 |"
  echo "| --- | --- | --- |"
  if [[ -f "$kernel" ]]; then echo "| kernel.macho | $(size_of "$kernel") | \`${kernel_sha}\` |"; fi
  if [[ -f "$payload" ]]; then echo "| payload.img | $(size_of "$payload") | \`${payload_sha}\` |"; fi
  if [[ -f "$boot" ]]; then echo "| boot.img | $(size_of "$boot") | \`${boot_sha}\` |"; fi
  if [[ -f "$seed" ]]; then echo "| data.dbr | $(size_of "$seed") | \`${seed_sha}\` |"; fi
  if [[ -f "$userdata" ]]; then echo "| userdata-root.img | $(size_of "$userdata") | \`${userdata_sha}\` |"; fi
  echo
  echo "All files come from the same run. The owner key is generated per run, so do not mix files from different releases."
  echo
  echo "userdata-root.img is split into ${part_mib} MiB parts named userdata-root.img.part-NN. Reassemble on Linux/macOS with:"
  echo
  echo '```sh'
  echo 'cat userdata-root.img.part-* > userdata-root.img'
  echo "shasum -a 256 userdata-root.img   # expected ${userdata_sha}"
  echo '```'
  echo
  echo "payload.img and userdata-root.img contain Apple software; keep this repository private."
} > "$body_file"

# --- create draft release ----------------------------------------------------
json_body=$(python3 - "$body_file" "$tag" <<'PY'
import json, sys
body = open(sys.argv[1], encoding='utf-8').read()
print(json.dumps({
    "tag_name": sys.argv[2],
    "name": "OPD2404 macOS 27 - " + sys.argv[2],
    "body": body,
    "draft": True,
    "prerelease": True,
}))
PY
)
code=$(curl -sS -o "$resp_file" -w '%{http_code}' -X POST \
  "$api/repos/$PUBLISH_REPO/releases" \
  -H "Authorization: Bearer $PUBLISH_TOKEN" -H "Accept: application/vnd.github+json" \
  -H "Content-Type: application/json" --data-binary "$json_body" || true)
if [[ "$code" != 201 ]]; then
  echo "publish: creating the release failed (HTTP $code): $(head -c 500 "$resp_file")" >&2
  exit 1
fi
release_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$resp_file")
echo "publish: draft release $release_id created"

# --- upload helpers ----------------------------------------------------------
upload_asset() { # local_file asset_name
  local file="$1" name="$2" size attempt code
  size=$(size_of "$file")
  for attempt in 1 2 3 4 5; do
    code=$(curl -sS -o "$resp_file" -w '%{http_code}' --max-time 7200 \
      -X POST "$upload/repos/$PUBLISH_REPO/releases/$release_id/assets?name=$name" \
      -H "Authorization: Bearer $PUBLISH_TOKEN" -H "Accept: application/vnd.github+json" \
      -H "Content-Type: application/octet-stream" -H "Content-Length: $size" \
      --upload-file "$file" || true)
    if [[ "$code" == 201 ]]; then
      echo "publish: uploaded $name ($size bytes, attempt $attempt)"
      return 0
    fi
    echo "publish: upload of $name failed (HTTP $code, attempt $attempt): $(head -c 300 "$resp_file")" >&2
    sleep $((attempt * 20))
  done
  return 1
}

: > "$manifest_file"
record() { # name sha bytes
  printf '%s  %s  (%s bytes)\n' "$2" "$1" "$3" >> "$manifest_file"
}

if [[ -f "$kernel" ]]; then
  record kernel.macho "$kernel_sha" "$(size_of "$kernel")"
  upload_asset "$kernel" kernel.macho
fi
if [[ -f "$payload" ]]; then
  record payload.img "$payload_sha" "$(size_of "$payload")"
  upload_asset "$payload" payload.img
fi
if [[ -f "$boot" ]]; then
  record boot.img "$boot_sha" "$(size_of "$boot")"
  upload_asset "$boot" boot.img
fi
if [[ -f "$seed" ]]; then
  record data.dbr "$seed_sha" "$(size_of "$seed")"
  upload_asset "$seed" data.dbr
fi

# --- userdata in parts -------------------------------------------------------
if [[ -f "$userdata" ]]; then
  total=$(size_of "$userdata")
  offset_mib=0
  index=0
  while (( offset_mib * 1048576 < total )); do
    part_name=$(printf 'userdata-root.img.part-%02d' "$index")
    dd if="$userdata" of="$chunk_file" bs=1048576 skip="$offset_mib" count="$part_mib" 2>/dev/null
    part_size=$(size_of "$chunk_file")
    if (( part_size == 0 )); then
      echo "publish: empty part $index for $userdata" >&2
      exit 1
    fi
    part_sha=$(sha256 "$chunk_file")
    record "$part_name" "$part_sha" "$part_size"
    upload_asset "$chunk_file" "$part_name"
    : > "$chunk_file"
    offset_mib=$((offset_mib + part_mib))
    index=$((index + 1))
  done
  echo "publish: userdata uploaded in $index part(s)"
fi

{
  echo "# OPD2404 macOS 27 run ${RUN_ID}"
  echo "run: ${RUN_URL}"
  echo "unique_chip_id: ${UNIQUE_CHIP_ID:-not set}"
  cat "$manifest_file"
} > "$body_file"
upload_asset "$body_file" manifest.txt

# --- publish -----------------------------------------------------------------
code=$(curl -sS -o "$resp_file" -w '%{http_code}' -X PATCH \
  "$api/repos/$PUBLISH_REPO/releases/$release_id" \
  -H "Authorization: Bearer $PUBLISH_TOKEN" -H "Accept: application/vnd.github+json" \
  -H "Content-Type: application/json" -d '{"draft":false}' || true)
if [[ "$code" != 200 ]]; then
  echo "publish: publishing the release failed (HTTP $code): $(head -c 300 "$resp_file")" >&2
  exit 1
fi
html_url=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["html_url"])' "$resp_file")
echo "publish: release published at $html_url"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo
    echo "**Images published:** $html_url"
    echo
    echo '```'
    cat "$manifest_file"
    echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
fi
