#!/usr/bin/env bash
#
# app-daemon-proto.sh — generation and compatibility checks for the
# Protobuf wire contracts under Protocol/.
#
# Selects the schema module with PROTO_MODULE (default `app-daemon`):
#   app-daemon  the language-neutral app–daemon wire contract
#               (Protocol/app-daemon, wikid.appdaemon.v1)
#   wiki-api    the application protocol contract
#               (Protocol/wiki-api, wiki.api.v1)
#
# Subcommands:
#   tools            install pinned codegen tools into tmp/app-daemon-tools
#                    (verifies every artifact's SHA-256 against
#                    Protocol/app-daemon/tools.lock.json — the same pinned
#                    toolchain and lock serve every module)
#   generate         regenerate the committed Swift bindings in place
#   check            drift + lint + breaking checks (incl. the schema-edit
#                    controls) — no writes to committed files
#   update-baseline  regenerate <module>/baseline/image.binpb (and, for
#                    wiki-api, baseline/image.json)
#                    (compatibility review REQUIRED before committing)
#   interop-build    build the Rust interop peer with `cargo build --locked`
#                    (app-daemon module only)
#
# Ordinary `swift build` never needs this script: the generated Swift is
# committed. CI runs `tools`, `check`, and `interop-build` before the Swift
# jobs that need them.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS_DIR="$REPO_ROOT/tmp/app-daemon-tools"

log() { printf '%s\n' "$*"; }
fail() { printf 'app-daemon-proto: FAIL: %s\n' "$*" >&2; exit 1; }

fail_module() {
  printf 'app-daemon-proto: FAIL: unknown PROTO_MODULE '"'"'%s'"'"' (expected: app-daemon|wiki-api)\n' "$1" >&2
  exit 1
}

fail_module_dir() {
  printf 'app-daemon-proto: FAIL: %s must have exactly one directory under proto/ holding .proto files\n' "$1" >&2
  exit 1
}

# --- module configuration ------------------------------------------------
#
# Every module-specific value is resolved here, in one place.
PROTO_MODULE="${PROTO_MODULE:-app-daemon}"
case "$PROTO_MODULE" in
  app-daemon|wiki-api) ;;
  *) fail_module "$PROTO_MODULE" ;;
esac

PROTO_DIR="$REPO_ROOT/Protocol/$PROTO_MODULE"
# The pinned toolchain and its lock are shared: every module builds with the
# same protoc, Buf, and Swift plugin versions.
LOCK="$REPO_ROOT/Protocol/app-daemon/tools.lock.json"
BASELINE="$PROTO_DIR/baseline/image.binpb"
DESCRIPTOR_JSON="$PROTO_DIR/baseline/image.json"
GENERATED_DIR="$PROTO_DIR/generated/swift"

case "$PROTO_MODULE" in
  app-daemon)
    CONTRACT_DOC="plans/app-daemon-wire-contract.md"
    GENERATE_TARGET="generate-app-daemon-proto"
    UPDATE_BASELINE_TARGET="update-app-daemon-proto-baseline"
    # The canonical breaking edit: remove home_page_id from WikiDescriptor
    # WITHOUT reserving the number/name. Its two comment lines stay.
    EDIT_FILE_BREAKING="wikid/appdaemon/v1/registry.proto"
    EDIT_LINE_BREAKING="  optional PageId home_page_id = 5;"
    EDIT_MSG_BREAKING="WikiDescriptor"
    EDIT_FIELD_BREAKING="home_page_id"
    # Additive probe: a new field on the capabilities reply. The anchor is
    # the reply's last field line (unique in capabilities.proto).
    EDIT_FILE_NONBREAKING="wikid/appdaemon/v1/capabilities.proto"
    EDIT_LINE_ANCHOR="  google.protobuf.Timestamp served_at = 4;"
    EDIT_LINE_INSERT="  string future_probe = 5;"
    ;;
  wiki-api)
    CONTRACT_DOC="plans/application-protocol-v1.md"
    GENERATE_TARGET="generate-wiki-api-proto"
    UPDATE_BASELINE_TARGET="update-wiki-api-proto-baseline"
    # The only schema that declares a service (WikiApi, 19 rpcs). The gRPC
    # plugin runs on this file alone: emitting per input file, it would
    # otherwise drop "This file contained no services" stubs next to the
    # message bindings of the other six schemas.
    SERVICE_PROTO="wiki/api/v1/service.proto"
    # The canonical breaking edit: remove contract_version from
    # GetCapabilitiesReply WITHOUT reserving the number/name. Not an ID
    # wrapper field — every wrapper's line is identical, so a deleted
    # wrapper line would not prove which field the gate detected.
    EDIT_FILE_BREAKING="wiki/api/v1/wiki.proto"
    EDIT_LINE_BREAKING="  uint32 contract_version = 1;"
    EDIT_MSG_BREAKING="GetCapabilitiesReply"
    EDIT_FIELD_BREAKING="contract_version"
    # Additive probe: a new field on the (intentionally empty) capabilities
    # request, outside its reserved range. The anchor is the request's
    # reserved line — the ONLY `reserved 1 to 16;` in wiki.proto.
    EDIT_FILE_NONBREAKING="wiki/api/v1/wiki.proto"
    EDIT_LINE_ANCHOR="  reserved 1 to 16;"
    EDIT_LINE_INSERT="  string future_probe = 99;"
    ;;
esac

# The package subdirectory is the single directory under proto/ that holds
# .proto files (wikid/appdaemon/v1 for app-daemon, wiki/api/v1 for wiki-api).
PACKAGE_DIR="$(cd "$PROTO_DIR" 2>/dev/null && find proto -name '*.proto' -exec dirname {} \; | sed 's|^proto/||' | sort -u)"
if [ -z "$PACKAGE_DIR" ] || [ "$(printf '%s\n' "$PACKAGE_DIR" | wc -l | tr -d ' ')" != "1" ]; then
  fail_module_dir "$PROTO_DIR"
fi

# All schema files are enumerated per codegen invocation inside run_codegen
# (module-relative, stable order; protoc needs each input under the -I proto
# include root, so paths stay module-relative).

json_field() {
  # json_field <file> <python-expr over d>
  python3 - "$1" "$2" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
keys = sys.argv[2].split(".")
value = d
for key in keys:
    value = value[key]
print(value)
PYEOF
}

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# --- tools -------------------------------------------------------------

install_tool() {
  # install_tool <name> <url> <digest> — echoes the verified archive path.
  # ALL log lines go to stderr: this function runs inside $(...) capture,
  # so anything on stdout corrupts the returned path.
  local name="$1" url="$2" digest="$3"
  local downloads="$TOOLS_DIR/downloads"
  mkdir -p "$downloads"
  local archive="$downloads/$(basename "$url")"
  if [ ! -f "$archive" ]; then
    log "downloading $name" >&2
    # -f turns HTTP errors (CDN 429/5xx pages) into failures instead of
    # saved error pages that only the digest gate would catch; retries
    # absorb transient runner-network blips.
    curl -fSL --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 15 -o "$archive" "$url" || fail "download failed: $url"
  fi
  local actual
  actual="$(sha256_of "$archive")"
  if [ "$actual" != "$digest" ]; then
    # Discard the mismatched bytes so a rerun fetches fresh instead of
    # re-verifying the same corrupt file forever.
    rm -f "$archive"
    fail "$name digest mismatch: expected $digest, got $actual"
  fi
  log "verified $name (sha256 ok)" >&2
  echo "$archive"
}

build_from_source() {
  # build_from_source <archive> <product> <binary-name> [pin-verify-version]
  local archive="$1" product="$2" binary="$3" pin_verify="${4:-}"
  if [ -x "$TOOLS_DIR/bin/$binary" ]; then return 0; fi
  mkdir -p "$TOOLS_DIR/src"
  # Locate (or extract) the checkout that declares this product. GitHub
  # tag-only source archives are named `<tag>.tar.gz` (e.g. `1.41.0`)
  # but extract to `<repo>-<tag>/` — never derive paths from the filename.
  local src
  src="$(grep -rls "name: \"$product\"" "$TOOLS_DIR/src" --include=Package.swift 2>/dev/null \
    | head -1 | xargs dirname 2>/dev/null)"
  if [ -z "$src" ]; then
    tar xzf "$archive" -C "$TOOLS_DIR/src"
    src="$(grep -rls "name: \"$product\"" "$TOOLS_DIR/src" --include=Package.swift 2>/dev/null \
      | head -1 | xargs dirname 2>/dev/null)"
  fi
  [ -n "$src" ] || fail "cannot locate a checked-out source for $product"
  log "building $binary from pinned source in $src (this takes a minute)"
  # Pin transitive dependencies to the versions proven to build in this
  # repo (swift-protobuf 1.42.0 requires a newer macOS deployment target
  # than this pinned plugin build uses). Written fresh each run; verified
  # post-build below.
  if [ -n "$pin_verify" ]; then
    cat > "$src/Package.resolved" <<PINS
{
  "pins" : [
    {
      "identity" : "grpc-swift-2",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/grpc/grpc-swift-2.git",
      "state" : {
        "revision" : "e31eb485c4575e0dbed3d1925e24084f755ac6e8",
        "version" : "2.4.4"
      }
    },
    {
      "identity" : "swift-collections",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-collections.git",
      "state" : {
        "revision" : "88754449ab766a739610b660e117762115fabc9c",
        "version" : "1.7.6"
      }
    },
    {
      "identity" : "swift-protobuf",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-protobuf.git",
      "state" : {
        "revision" : "fed2f76413026cb0ae90999a8c9116949dfe6aa6",
        "version" : "1.41.0"
      }
    }
  ],
  "version" : 3
}
PINS
  fi
  (cd "$src" && swift build -c release --product "$product") \
    || fail "swift build failed for $product"
  if [ -f "$src/Package.resolved" ] && [ -n "$pin_verify" ]; then
    grep -q "\"$pin_verify\"" "$src/Package.resolved" \
      || fail "$product dependency pin did not hold (expected $pin_verify in Package.resolved)"
  fi
  # Resolve the products directory via SwiftPM itself: the layout varies
  # by toolchain (`.build/release/`, `.build/<triple>/release/`, or the
  # xcbuild `.build/out/Products/Release/`), so a hardcoded path breaks
  # on newer toolchains.
  local bin_dir
  bin_dir="$(cd "$src" && swift build --show-bin-path -c release --product "$product" 2>/dev/null | tail -1)" \
    || fail "cannot resolve bin path for $product"
  [ -x "$bin_dir/$product" ] \
    || fail "missing build output for $product (expected $bin_dir/$product)"
  cp "$bin_dir/$product" "$TOOLS_DIR/bin/$binary"
}

cmd_tools() {
  mkdir -p "$TOOLS_DIR/bin"
  local platform="macos_aarch64"
  [ "$(uname -m)" = "x86_64" ] && platform="macos_x86_64"

  local protoc_url protoc_digest buf_url buf_digest
  protoc_url="$(json_field "$LOCK" platforms.$platform.protoc.url)"
  protoc_digest="$(json_field "$LOCK" platforms.$platform.protoc.sha256)"
  buf_url="$(json_field "$LOCK" platforms.$platform.buf.url)"
  buf_digest="$(json_field "$LOCK" platforms.$platform.buf.sha256)"

  local protoc_zip buf_tgz
  protoc_zip="$(install_tool protoc "$protoc_url" "$protoc_digest")"
  buf_tgz="$(install_tool buf "$buf_url" "$buf_digest")"

  if [ ! -x "$TOOLS_DIR/bin/protoc" ]; then
    rm -rf "$TOOLS_DIR/protoc-dist"
    unzip -q -o "$protoc_zip" -d "$TOOLS_DIR/protoc-dist" \
      || fail "protoc unzip failed"
    cp "$TOOLS_DIR/protoc-dist/bin/protoc" "$TOOLS_DIR/bin/protoc"
  fi
  if [ ! -x "$TOOLS_DIR/bin/buf" ]; then
    local tmpdir="$TOOLS_DIR/.buf-extract"
    rm -rf "$tmpdir"; mkdir -p "$tmpdir"
    tar xzf "$buf_tgz" -C "$tmpdir"
    # The tarball extracts with a top-level `buf/` directory (buf/bin/buf).
    cp "$tmpdir/buf/bin/buf" "$TOOLS_DIR/bin/buf" \
      || cp "$tmpdir/bin/buf" "$TOOLS_DIR/bin/buf" \
      || fail "buf extraction failed"
    rm -rf "$tmpdir"
  fi

  local sp_archive gsp_archive
  sp_archive="$(install_tool protoc-gen-swift \
    "$(json_field "$LOCK" platforms.$platform.protoc_gen_swift.url)" \
    "$(json_field "$LOCK" platforms.$platform.protoc_gen_swift.sha256)")"
  gsp_archive="$(install_tool protoc-gen-grpc-swift-2 \
    "$(json_field "$LOCK" platforms.$platform.protoc_gen_grpc_swift_2.url)" \
    "$(json_field "$LOCK" platforms.$platform.protoc_gen_grpc_swift_2.sha256)")"
  build_from_source "$sp_archive" protoc-gen-swift protoc-gen-swift
  build_from_source "$gsp_archive" protoc-gen-grpc-swift-2 protoc-gen-grpc-swift-2 "1.41.0"

  chmod +x "$TOOLS_DIR/bin"/*
  for tool in protoc buf protoc-gen-swift protoc-gen-grpc-swift-2; do
    [ -x "$TOOLS_DIR/bin/$tool" ] \
      || fail "$tool did not install (expected $TOOLS_DIR/bin/$tool)"
  done
  log "tools ready in $TOOLS_DIR/bin"
}

require_tools() {
  # Every module requires all four tools: Buf drives lint + breaking for
  # every module, and protoc-gen-grpc-swift-2 stays installed even though
  # wiki-api codegen does not invoke it.
  for tool in protoc buf protoc-gen-swift protoc-gen-grpc-swift-2; do
    [ -x "$TOOLS_DIR/bin/$tool" ] || cmd_tools
  done
}

# --- generation --------------------------------------------------------

run_codegen() {
  # run_codegen <output-dir> — protoc with the module's plugin set over the
  # module's schema files. Enumerated here, inside $PROTO_DIR: module-
  # relative paths under the -I proto include root (protoc rejects absolute
  # input paths).
  local out="$1"
  mkdir -p "$out"
  local proto_files=()
  while IFS= read -r f; do proto_files+=("$f"); done \
    < <(cd "$PROTO_DIR" && find proto -name '*.proto' | LC_ALL=C sort)
  local plugin_args=()
  case "$PROTO_MODULE" in
    app-daemon)
      plugin_args=(
        --plugin=protoc-gen-swift="$TOOLS_DIR/bin/protoc-gen-swift"
        --plugin=protoc-gen-grpc-swift-2="$TOOLS_DIR/bin/protoc-gen-grpc-swift-2"
        --swift_opt=Visibility=Public
        --swift_out="$out"
        --grpc-swift-2_opt=Visibility=Public
        --grpc-swift-2_out="$out"
      )
      ;;
    wiki-api)
      # Messages plus the WikiApi service client. The gRPC plugin runs in the
      # SECOND invocation below over SERVICE_PROTO only (same pinned plugin
      # and Visibility=Public option as the app-daemon arm), so the generated
      # tree gains exactly one .grpc.swift and the message bindings here stay
      # byte-identical. See plans/application-protocol-v1.md and
      # plans/single-application-api.md Phase 2: the client stubs compile in
      # the WikiAPIGRPC target; the messages remain the plain-contract
      # surface (WikiAPIContract).
      plugin_args=(
        --plugin=protoc-gen-swift="$TOOLS_DIR/bin/protoc-gen-swift"
        --swift_opt=Visibility=Public
        --swift_out="$out"
      )
      ;;
  esac
  (cd "$PROTO_DIR" && "$TOOLS_DIR/protoc-dist/bin/protoc" \
    -I proto -I "$TOOLS_DIR/protoc-dist/include" \
    "${plugin_args[@]}" \
    "${proto_files[@]}") \
    || fail "protoc generation failed"
  case "$PROTO_MODULE" in
    wiki-api)
      # Second invocation: the WikiApi service client (service.grpc.swift),
      # generated from SERVICE_PROTO alone so no "no services" stubs appear
      # for the message-only schemas. ExtraModuleImports names the message
      # target: the plugin assumes messages and stubs share one Swift module
      # (true for app-daemon), so the stub would not see WikiAPIContract's
      # types without the explicit import.
      (cd "$PROTO_DIR" && "$TOOLS_DIR/protoc-dist/bin/protoc" \
        -I proto -I "$TOOLS_DIR/protoc-dist/include" \
        --plugin=protoc-gen-grpc-swift-2="$TOOLS_DIR/bin/protoc-gen-grpc-swift-2" \
        --grpc-swift-2_opt=Visibility=Public \
        --grpc-swift-2_opt=ExtraModuleImports=WikiAPIContract \
        --grpc-swift-2_out="$out" \
        "$SERVICE_PROTO") \
        || fail "protoc service stub generation failed"
      ;;
  esac
}

write_descriptor_json() {
  # write_descriptor_json <output-path> — the plain FileDescriptorSet as
  # JSON. --as-file-descriptor-set excludes Buf's own image extensions, so
  # the file parses as descriptor.proto alone (the contract tests read it).
  (cd "$PROTO_DIR" && "$TOOLS_DIR/bin/buf" build proto --as-file-descriptor-set -o "$1") \
    || fail "buf build (descriptor JSON) failed"
}

cmd_generate() {
  require_tools
  rm -rf "$GENERATED_DIR/$PACKAGE_DIR"
  run_codegen "$GENERATED_DIR"
  log "generated Swift refreshed in $GENERATED_DIR/$PACKAGE_DIR"
}

# --- checks ------------------------------------------------------------

buf_lint() {
  (cd "$PROTO_DIR" && "$TOOLS_DIR/bin/buf" lint proto) \
    || fail "buf lint failed"
}

buf_breaking_against() {
  # buf_breaking_against <baseline-image-path> — returns nonzero on breaking
  (cd "$PROTO_DIR" && "$TOOLS_DIR/bin/buf" breaking proto --against "$1")
}

# --- per-module schema-edit controls -------------------------------------
#
# The check must prove the Buf gate works, not just run it. Each `check`
# invocation edits throwaway copies of the schema: an UNCHANGED copy and an
# ADDITIVE copy must pass lint+breaking, and a BREAKING copy must fail the
# breaking check with output naming the edited message and field. If the
# gate ever stops detecting the edit, the control fails the check.
#
# Each edit asserts its target line occurs exactly once in its file and that
# exactly one line changed — a moved or renamed target line must fail loudly
# instead of silently editing nothing. The per-module edit table lives in
# the module-configuration block above.

delete_line_once() {
  # delete_line_once <file> <exact-line>
  local file="$1" line="$2" count
  count="$(grep -c -F -x -- "$line" "$file")" || count=0
  [ "$count" -eq 1 ] \
    || fail "control edit: target line occurs $count times (expected exactly 1) in $file: $line"
  awk -v target="$line" '!removed && $0 == target { removed = 1; next } { print }' \
    "$file" > "$file.tmp" || fail "control edit: awk failed on $file"
  mv "$file.tmp" "$file"
}

insert_line_once_after() {
  # insert_line_once_after <file> <exact-anchor-line> <new-line>
  local file="$1" anchor="$2" newline="$3" count
  count="$(grep -c -F -x -- "$anchor" "$file")" || count=0
  [ "$count" -eq 1 ] \
    || fail "control edit: anchor line occurs $count times (expected exactly 1) in $file: $anchor"
  awk -v anchor="$anchor" -v newline="$newline" \
    '{ print } !inserted && $0 == anchor { print newline; inserted = 1 }' \
    "$file" > "$file.tmp" || fail "control edit: awk failed on $file"
  mv "$file.tmp" "$file"
}

assert_one_line_changed() {
  # assert_one_line_changed <before-file> <after-file> <label>
  # No `|| fallback` here: under pipefail a nonzero diff exit would clobber
  # the captured count. Without -e the assignment just proceeds.
  local before="$1" after="$2" label="$3" changed
  changed="$(diff "$before" "$after" | grep -c '^[<>]')"
  [ "$changed" -eq 1 ] \
    || fail "$label control edit: expected exactly one changed line, got $changed"
}

apply_control_edit() {
  # apply_control_edit <control-name> <copy-root> — mutates the throwaway
  # schema copy for one control. `unchanged` applies nothing.
  local control="$1" root="$2"
  case "$control" in
    unchanged) ;;
    additive)
      local file="$root/proto/$EDIT_FILE_NONBREAKING"
      cp "$file" "$file.before"
      insert_line_once_after "$file" "$EDIT_LINE_ANCHOR" "$EDIT_LINE_INSERT"
      assert_one_line_changed "$file.before" "$file" "additive"
      rm -f "$file.before"
      ;;
    breaking)
      local file="$root/proto/$EDIT_FILE_BREAKING"
      cp "$file" "$file.before"
      delete_line_once "$file" "$EDIT_LINE_BREAKING"
      assert_one_line_changed "$file.before" "$file" "breaking"
      rm -f "$file.before"
      ;;
  esac
}

run_schema_edit_controls() {
  # Three child directories under the check's temporary root, each holding
  # a fresh copy of buf.yaml + proto/ so no edit leaks between controls.
  local controls="unchanged additive breaking" control dir output
  for control in $controls; do
    dir="$CHECK_TMP_ROOT/$control"
    mkdir -p "$dir"
    cp "$PROTO_DIR/buf.yaml" "$dir/buf.yaml"
    cp -R "$PROTO_DIR/proto" "$dir/proto"
    apply_control_edit "$control" "$dir"
  done
  for control in $controls; do
    dir="$CHECK_TMP_ROOT/$control"
    if ! (cd "$dir" && "$TOOLS_DIR/bin/buf" build proto >/dev/null 2>&1); then
      fail "$control control failed: buf build rejected the schema copy (schema or config error)"
    fi
    if output="$(cd "$dir" && "$TOOLS_DIR/bin/buf" breaking proto --against "$BASELINE" 2>&1)"; then
      if [ "$control" = "breaking" ]; then
        fail "breaking control failed: buf accepted a breaking edit (removed field without reservation)"
      fi
      log "$control control: passes"
    else
      if [ "$control" != "breaking" ]; then
        printf '%s\n' "$output" | head -20 >&2
        fail "$control control failed: buf rejected an UNBREAKING schema copy (baseline/config mismatch)"
      fi
      printf '%s\n' "$output" | grep -q -- "$EDIT_MSG_BREAKING" \
        || fail "breaking control: buf rejection does not name $EDIT_MSG_BREAKING; output was:
$output"
      printf '%s\n' "$output" | grep -q -- "$EDIT_FIELD_BREAKING" \
        || fail "breaking control: buf rejection does not name $EDIT_FIELD_BREAKING; output was:
$output"
      log "breaking control: correctly rejected ($EDIT_MSG_BREAKING.$EDIT_FIELD_BREAKING)"
    fi
  done
}

# --- check pipeline ------------------------------------------------------

CHECK_TMP_ROOT=""

cleanup_check_tmp() {
  if [ -n "$CHECK_TMP_ROOT" ]; then
    rm -rf "$CHECK_TMP_ROOT"
    CHECK_TMP_ROOT=""
  fi
}

cmd_check() {
  require_tools

  # One temporary root per invocation, removed on every exit path (fail
  # exits nonzero, so the trap — not in-line cleanup — owns removal).
  mkdir -p "$REPO_ROOT/tmp"
  CHECK_TMP_ROOT="$(mktemp -d "$REPO_ROOT/tmp/proto-check-XXXXXX")"
  trap cleanup_check_tmp EXIT

  log "== drift check (regenerate + compare committed bindings)"
  local scratch="$CHECK_TMP_ROOT/drift"
  run_codegen "$scratch"
  if ! diff -r "$GENERATED_DIR/$PACKAGE_DIR" "$scratch/$PACKAGE_DIR" >/dev/null 2>&1; then
    diff -rq "$GENERATED_DIR/$PACKAGE_DIR" "$scratch/$PACKAGE_DIR" | head -20
    fail "generated Swift drifted from the committed bindings; run make $GENERATE_TARGET"
  fi
  log "drift: none"

  if [ "$PROTO_MODULE" = "wiki-api" ]; then
    log "== descriptor drift check (baseline/image.json)"
    [ -f "$DESCRIPTOR_JSON" ] \
      || fail "missing descriptor JSON $DESCRIPTOR_JSON (run make $UPDATE_BASELINE_TARGET after review)"
    local json_scratch="$CHECK_TMP_ROOT/image.json"
    write_descriptor_json "$json_scratch"
    if ! diff -r "$DESCRIPTOR_JSON" "$json_scratch" >/dev/null 2>&1; then
      diff -u "$DESCRIPTOR_JSON" "$json_scratch" | head -20
      fail "committed descriptor JSON drifted from the schemas; run make $UPDATE_BASELINE_TARGET"
    fi
    log "descriptor drift: none"
  fi

  log "== buf lint"
  buf_lint

  log "== breaking check against the committed baseline"
  [ -f "$BASELINE" ] || fail "missing baseline image $BASELINE (run make $UPDATE_BASELINE_TARGET after review)"
  if ! buf_breaking_against "$BASELINE"; then
    fail "schema edits break wire compatibility against the accepted baseline"
  fi
  log "breaking check: compatible"

  log "== schema-edit controls (prove the gate detects its target edit)"
  run_schema_edit_controls

  log "== check-$PROTO_MODULE-proto: ALL PASSED"
}

cmd_update_baseline() {
  require_tools
  mkdir -p "$(dirname "$BASELINE")"
  (cd "$PROTO_DIR" && "$TOOLS_DIR/bin/buf" build proto -o "$BASELINE") \
    || fail "buf build failed"
  log "baseline image refreshed: $BASELINE"
  if [ "$PROTO_MODULE" = "wiki-api" ]; then
    write_descriptor_json "$DESCRIPTOR_JSON"
    log "descriptor JSON refreshed: $DESCRIPTOR_JSON"
  fi
  log "REQUIREMENT: commit this only after a compatibility review ($CONTRACT_DOC)"
}

# --- interop -----------------------------------------------------------

cmd_interop_build() {
  # The Rust peer consumes the app–daemon schemas only.
  [ "$PROTO_MODULE" = "app-daemon" ] \
    || fail "interop-build requires PROTO_MODULE=app-daemon (got '$PROTO_MODULE')"
  local crate="$REPO_ROOT/tools/app-daemon-interop"
  export PROTOC="$TOOLS_DIR/bin/protoc"
  export PROTOC_INCLUDE="$TOOLS_DIR/protoc-dist/include"
  (cd "$crate" && cargo build --locked) \
    || fail "cargo build --locked failed (run 'cargo update' ONLY with a deliberate crate bump)"
  log "interop peer built: $crate/target/debug/app-daemon-interop"
}

# --- dispatch ----------------------------------------------------------

case "${1:-}" in
  tools) cmd_tools ;;
  generate) cmd_generate ;;
  check) cmd_check ;;
  update-baseline) cmd_update_baseline ;;
  interop-build) cmd_interop_build ;;
  *) fail "unknown subcommand '${1:-}' (expected: tools|generate|check|update-baseline|interop-build)" ;;
esac
