#!/usr/bin/env bash
set -euo pipefail

script="tools/ci/skopeo-mod-image-oci-check.sh"

bash -n "$script"

expect_failure() {
  local expected="$1"
  shift
  local output
  if output="$("$@" 2>&1)"; then
    echo "FATAL: command unexpectedly succeeded: $*" >&2
    exit 1
  fi
  if ! grep -Fq "$expected" <<< "$output"; then
    printf 'FATAL: expected failure text not found: %s\noutput:\n%s\n' "$expected" "$output" >&2
    exit 1
  fi
}

expect_success() {
  local context="$1"
  shift
  local output
  if ! output="$("$@" 2>&1)"; then
    printf 'FATAL: %s rejected valid fixture\noutput:\n%s\n' "$context" "$output" >&2
    exit 1
  fi
  grep -Fq 'skopeo OCI static check passed' <<<"$output" || {
    printf 'FATAL: %s missing pass marker\noutput:\n%s\n' "$context" "$output" >&2
    exit 1
  }
}

expect_failure 'usage: skopeo-mod-image-oci-check.sh <mod> <publish-arch> <image-archive> <image-ref>' bash "$script"
expect_failure 'FATAL: unsupported mod: jellyfin' bash "$script" jellyfin amd64 image.tar ref
expect_failure 'FATAL: unsupported publish arch: x86' bash "$script" plex x86 image.tar ref
expect_failure 'FATAL: missing image archive: missing.tar' bash "$script" plex amd64 missing.tar ref

tmp="$(mktemp -d "${TMPDIR:-/tmp}/skopeo-oci-static.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fixture_root="$tmp/layer-root"
mkdir -p \
  "$fixture_root/opt/sqlite3-lsio-mod/artifacts/linux-arm64/generic" \
  "$fixture_root/opt/sqlite3-lsio-mod/lib" \
  "$tmp/fixture-oci/blobs/sha256" \
  "$tmp/bin"
printf 'replacement\n' >"$fixture_root/opt/sqlite3-lsio-mod/artifacts/linux-arm64/generic/libsqlite3.so"
for lib in arch.sh logging.sh manifest-parser.sh selector.sh sha.sh swap.sh; do
  printf '# fixture %s\n' "$lib" >"$fixture_root/opt/sqlite3-lsio-mod/lib/$lib"
done
artifact_sha="$(sha256sum "$fixture_root/opt/sqlite3-lsio-mod/artifacts/linux-arm64/generic/libsqlite3.so" | awk '{print $1}')"
write_manifest() {
  local version="$1" status="$2"
  cat >"$fixture_root/opt/sqlite3-lsio-mod/baked-pins.txt" <<EOF_MANIFEST
meta|4|release_tag|test|generated_at|2026-09-11T00:00:00Z
artifact|${version}|emby|emby-fixture|linux-arm64|generic|artifacts/linux-arm64/generic/libsqlite3.so|/app/emby/lib/libsqlite3.so.3.49.2|${artifact_sha}|${status}
EOF_MANIFEST
}
write_manifest 2 supported

config_digest='2222222222222222222222222222222222222222222222222222222222222222'
layer_digest='1111111111111111111111111111111111111111111111111111111111111111'
diff_digest='3333333333333333333333333333333333333333333333333333333333333333'
cat >"$tmp/manifest.json" <<EOF_JSON
{"config":{"digest":"sha256:${config_digest}","size":1},"layers":[{"digest":"sha256:${layer_digest}","size":1}]}
EOF_JSON
cat >"$tmp/config.json" <<EOF_JSON
{"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":["sha256:${diff_digest}"]},"config":{"Labels":{}}}
EOF_JSON
printf '{}\n' >"$tmp/config-blob"

cat >"$tmp/bin/skopeo-fixture" <<'EOF_SKOPEO'
#!/usr/bin/env bash
set -euo pipefail
case "$1|$2" in
  copy\|--format)
    destination="$5"
    oci_dir="${destination#oci:}"
    oci_dir="${oci_dir%:mod-check}"
    mkdir -p "$oci_dir/blobs/sha256"
    cp "$FIXTURE_LAYER" "$oci_dir/blobs/sha256/$FIXTURE_LAYER_DIGEST"
    cp "$FIXTURE_CONFIG_BLOB" "$oci_dir/blobs/sha256/$FIXTURE_CONFIG_DIGEST"
    ;;
  inspect\|--raw) cat "$FIXTURE_MANIFEST_JSON" ;;
  inspect\|--config) cat "$FIXTURE_CONFIG_JSON" ;;
  *) exit 2 ;;
esac
EOF_SKOPEO
chmod +x "$tmp/bin/skopeo-fixture"
: >"$tmp/image.tar"

run_fixture_check() {
  tar -cf "$tmp/layer.tar" -C "$fixture_root" .
  FIXTURE_LAYER="$tmp/layer.tar" \
  FIXTURE_LAYER_DIGEST="$layer_digest" \
  FIXTURE_CONFIG_BLOB="$tmp/config-blob" \
  FIXTURE_CONFIG_DIGEST="$config_digest" \
  FIXTURE_MANIFEST_JSON="$tmp/manifest.json" \
  FIXTURE_CONFIG_JSON="$tmp/config.json" \
  SKOPEO_BIN="$tmp/bin/skopeo-fixture" \
    bash "$script" emby arm64 "$tmp/image.tar" fixture/image:test
}

expect_success valid-artifact-v2 run_fixture_check

mkdir -p "$fixture_root/opt/sqlite3-lsio-mod/pins"
printf 'fixture\n' >"$fixture_root/opt/sqlite3-lsio-mod/pins/versions.env"
expect_failure 'layer contains staged pin source' run_fixture_check
rm -rf "$fixture_root/opt/sqlite3-lsio-mod/pins"

write_manifest 1 supported
expect_failure 'unsupported artifact row version in baked-pins.txt: 1' run_fixture_check
write_manifest 2 pending_pool_review
expect_failure 'unsupported artifact row status in baked-pins.txt: pending_pool_review' run_fixture_check
write_manifest 2 supported

grep -Fq 'copy --format oci' "$script"
grep -Fq 'inspect --config' "$script"
grep -Fq 'inspect --raw' "$script"
grep -Fq 'baked_pins_text' "$script"
grep -Fq 'artifact_relpaths' "$script"
grep -Fq 'opt/sqlite3-lsio-mod/{relpath}' "$script"
grep -Fq 'if version != "2":' "$script"
grep -Fq 'support_status not in {"supported", "shadow_eligible"}' "$script"
grep -Fq 'staged pin source' "$script"
if grep -Fq '{"plex": "icu69", "emby": "generic"}' "$script"; then
  echo "FATAL: skopeo check still hardcodes one compatibility group per mod" >&2
  exit 1
fi

printf 'skopeo mod image OCI static checks passed\n'
