#!/usr/bin/env bash
#
# build.sh — compile Self Driving Wiki + its File Provider extension, bundle
# them into a proper macOS .app (with the .appex nested under Contents/PlugIns),
# embed provisioning profiles, and codesign inside-out.
#
#   ./build.sh [debug|release]
#
# Driven by the Makefile. NOT an Xcode/xcodebuild build: `swift build` produces
# the two binaries, this script does the bundling/signing Xcode would hide.
#
# Signing modes:
#   * Real (dev cert in keychain + profiles in signing/): full inside-out sign
#     with per-bundle entitlements + embedded profiles. Required for the File
#     Provider extension to load.
#   * Ad-hoc fallback (no cert): app still bundles/launches, but the extension
#     will NOT register as a File Provider. Fine for Phase 0/1 UI work.
#
# Identity selection is CONFIG-aware (#746): debug builds use DEV_IDENTITY
# (Apple Development, local-only) and release builds use DIST_IDENTITY
# (Developer ID Application, for distribution / notarization). The Makefile
# passes the right one via SIGN_IDENTITY; see plans/fix-signing-cert.md.
#
set -euo pipefail

CONFIG="${1:-debug}"

# Per-developer signing identifiers + dev identity. The defaults below are the
# upstream author's; bundle ids and App Groups are GLOBALLY UNIQUE across App
# Store Connect and cannot be reused, so anyone building against their own Apple
# Developer account overrides them via signing/local.config (gitignored). Write
# it from signing/local.config.example by hand, or generate the whole signing
# setup with signing/setup.sh. See plans/signing.md.
LOCAL_CONFIG="signing/local.config"
# shellcheck disable=SC1090
[ -f "${LOCAL_CONFIG}" ] && . "${LOCAL_CONFIG}"

APP_NAME="Self Driving Wiki"
APP_TARGET_NAME="WikiFS"
EXT_NAME="WikiFSFileProvider"
CTL_NAME="wikictl"
# wikid — the XPC daemon (plans/multi-wiki-daemon.md). Bundled as a proper
# XPC service at Contents/XPCServices/wikid.xpc so the system manages its
# lifecycle (no LaunchAgent, no launchctl, no stale-daemon races). Being a
# bundle means the provisioning profile embeds properly (codesign CLI can
# embed profiles in bundles, not bare Mach-Os), so the daemon can carry
# App Group + keychain entitlements — no AMFI kills, no TCC prompts.
DAEMON_NAME="wikid"
# podcast-token-helper: the FairPlay/Mescal signer for Apple Podcasts transcripts
# (dlopens the private PodcastsFoundation framework in an isolated process). Bundled
# under Contents/Helpers beside wikictl; WikiFSCore spawns it via Process. Private
# API — dev-signed / local only. See plans/podcast-transcripts.md.
PODCAST_HELPER_NAME="podcast-token-helper"
PDF2MD_NAME="pdf2md"
PDF2MD_SRC="tools/pdf2md/pdf2md"
DEFUDDLE_NAME="defuddle"
DEFUDDLE_SRC="tools/defuddle/defuddle"
# youtube-transcript / podcast-transcript — PEP 723 inline scripts spawned via
# `uv run --script` (same shape as pdf2md). Used by YouTubeTranscriptService
# and RSSPodcastTranscriptService respectively. Issues #811, #812.
YT_TRANSCRIPT_NAME="youtube-transcript"
YT_TRANSCRIPT_SRC="tools/youtube-transcript/youtube-transcript"
POD_TRANSCRIPT_NAME="podcast-transcript"
POD_TRANSCRIPT_SRC="tools/podcast-transcript/podcast-transcript"
# bun runtime — ACP JS-adapter providers (claude-acp via bunx) launch through
# it, and WikiFSApp's launch check expects Contents/Helpers/bun. The runtime
# login-shell locator (ACPBackend.defaultResolveBunRuntime) is a dev
# convenience; the shipped bundle must be self-contained.
BUN_NAME="bun"

# ---------------------------------------------------------------------------
# Resolve the bun runtime (hard requirement — see BUN_NAME above)
# ---------------------------------------------------------------------------
# Order: explicit BUN_BIN override, the mise-pinned bun (mise.toml pins the
# version this repo develops against), then PATH. A mise SHIM must not be
# bundled: shims re-exec the real binary through the user's mise install, so
# the "self-contained bundle" property would be a lie. Modern mise shims are
# COMPILED Mach-O binaries, so `file` cannot tell shim from runtime — a path
# under a shims directory is rejected explicitly. This gate is what the
# WikiFSApp launch-check comment calls "build.sh hard-fails when bun is
# absent". It runs BEFORE swift build so a machine without bun fails in
# seconds, not after a full compile.
BUN_BIN="${BUN_BIN:-}"
if [ -z "${BUN_BIN}" ] && command -v mise >/dev/null 2>&1; then
  BUN_BIN="$(mise which bun 2>/dev/null || true)"
fi
if [ -z "${BUN_BIN}" ] && command -v bun >/dev/null 2>&1; then
  BUN_BIN="$(command -v bun)"
fi
if [ -z "${BUN_BIN}" ] || [ ! -f "${BUN_BIN}" ]; then
  echo "✗ bun not found — required helper for ACP ingestion. Install the pinned runtime (mise install) or set BUN_BIN=<path-to-bun>." >&2
  exit 1
fi
if file "${BUN_BIN}" | grep -qi "script" || [[ "${BUN_BIN}" == */shims/* ]]; then
  echo "✗ ${BUN_BIN} is a shim, not the bun runtime — set BUN_BIN to the real path (mise which bun prints it)." >&2
  exit 1
fi
echo "→ bun runtime: ${BUN_BIN}"
BUNDLE_ID="${BUNDLE_ID:-org.sockpuppet.WikiFS}"
EXT_BUNDLE_ID="${EXT_BUNDLE_ID:-org.sockpuppet.WikiFS.FileProvider}"
APP_GROUP="${APP_GROUP:-group.org.sockpuppet.wiki}"
TEAM_ID="${TEAM_ID:-KK7E9G89GW}"
# wikid's bundle id — the XPC service name clients connect to AND the App ID its
# provisioning profile is issued against. Derived from BUNDLE_ID, NOT a shared
# constant: the daemon needs an explicit App ID to carry the App Group +
# keychain entitlements, and App IDs are globally unique across App Store
# Connect, so a hardcoded id is unprovisionable by every team except the one
# that registered it (their wikid.xpc then signs with NO entitlements and can't
# reach the shared keychain). WikiIdentifiers.daemonServiceID derives the same
# value, so client and service agree. Override in local.config if needed.
DAEMON_BUNDLE_ID="${DAEMON_BUNDLE_ID:-${BUNDLE_ID}.wikid}"
# Shared keychain access group (app + wikid daemon). Derived from the per-
# developer signing/local.config values (TEAM_ID + APP_GROUP): the App Group
# minus its "group." prefix, team-prefixed (keychain-access-groups REQUIRES the
# Team ID prefix). Set KEYCHAIN_ACCESS_GROUP in local.config to override. The
# same formula is baked into KeychainSecretStore at build time (tools/keychaingen
# → GeneratedKeychain.swift) and into the generated wikid entitlements below, so
# app, daemon, and code agree for ANY developer. See plans/keychain-sharing.md.
KEYCHAIN_ACCESS_GROUP="${KEYCHAIN_ACCESS_GROUP:-${TEAM_ID}.${APP_GROUP#group.}}"
MIN_MACOS="26.0"

APP_PROFILE="signing/WikiFS.provisionprofile"
EXT_PROFILE="signing/WikiFSFileProvider.provisionprofile"
DAEMON_PROFILE="signing/wikid.provisionprofile"
APP_ICON="build/AppIcon.icns"

BUILD_DIR="build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RESOURCES_DIR="${CONTENTS}/Resources"
PLUGINS_DIR="${CONTENTS}/PlugIns"
APPEX="${PLUGINS_DIR}/${EXT_NAME}.appex"
APPEX_CONTENTS="${APPEX}/Contents"
APPEX_MACOS="${APPEX_CONTENTS}/MacOS"
# wikictl is embedded under Contents/Helpers so the app can spawn it (Phase C)
# at a stable bundle-relative path; it is ALSO copied to build/wikictl for the
# Phase A gate to invoke directly.
HELPERS_DIR="${CONTENTS}/Helpers"
# XPC services directory — wikid.xpc lives here so the system manages its
# lifecycle (auto-launch on first NSXPCConnection, termination on idle).
XPC_SERVICES_DIR="${CONTENTS}/XPCServices"
DAEMON_XPC="${XPC_SERVICES_DIR}/wikid.xpc"
DAEMON_XPC_CONTENTS="${DAEMON_XPC}/Contents"
DAEMON_XPC_MACOS="${DAEMON_XPC_CONTENTS}/MacOS"

# Entitlements are GENERATED into build/ from the identifiers above, so the team
# prefix + App Group always track signing/local.config (no stale committed file
# baked to one developer's team). Written just before codesign.
APP_ENTITLEMENTS="${BUILD_DIR}/WikiFS.entitlements"
EXT_ENTITLEMENTS="${BUILD_DIR}/WikiFSFileProvider.entitlements"
# wikid XPC service entitlements — generated per-developer (same formula as
# the app entitlements). With a real provisioning profile, these allow the
# daemon to access the App Group container + shared keychain WITHOUT TCC
# prompts or AMFI kills (the bare-Mach-O limitation that forced stripping
# ALL entitlements in the LaunchAgent era is gone — bundles embed profiles).
DAEMON_ENTITLEMENTS="${BUILD_DIR}/wikid.entitlements"
VERSION="$(git describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null | sed 's/^v//' || true)"
if [ -z "${VERSION}" ] && [ -f VERSION ]; then VERSION="$(sed -n '1p' VERSION | tr -d '[:space:]')"; fi
VERSION="${VERSION:-0.0.0}"

# Build identifier: commit count + short SHA (e.g. "423-abc1234"). Monotone
# integer for Apple's build-number expectations, with the SHA baked in for
# traceability. Goes into CFBundleVersion (separate from the marketing
# VERSION above, which goes into CFBundleShortVersionString).
GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
GIT_COMMIT_COUNT="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
BUILD_VERSION="${GIT_COMMIT_COUNT}-${GIT_SHA}"

echo "→ swift build -c ${CONFIG}"
swift build -c "${CONFIG}"
BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"
APP_BIN="${BIN_DIR}/${APP_TARGET_NAME}"
EXT_BIN="${BIN_DIR}/${EXT_NAME}"
CTL_BIN="${BIN_DIR}/${CTL_NAME}"
DAEMON_BIN="${BIN_DIR}/${DAEMON_NAME}"
EXTRACTOR_FIXTURE_BIN="${BIN_DIR}/ExtractorProcessFixture"
PODCAST_HELPER_BIN="${BIN_DIR}/${PODCAST_HELPER_NAME}"
# The renderer asset-reference-extractor helper (manifest revision 5
# asset-read authority). Single-invocation, embedded JavaScriptCore. Copied
# into Contents/Helpers (same as wikictl) so the host can spawn it at a
# stable bundle-relative path; the resolver also finds the SwiftPM sibling
# under .build for bare swift build/test.
RENDERER_ASSET_HELPER_NAME="renderer-asset-reference-extractor-helper"
RENDERER_ASSET_HELPER_BIN="${BIN_DIR}/RendererAssetReferenceExtractorHelper"
for b in "${APP_BIN}" "${EXT_BIN}" "${CTL_BIN}" "${DAEMON_BIN}" "${EXTRACTOR_FIXTURE_BIN}" "${RENDERER_ASSET_HELPER_BIN}"; do
  [ -x "$b" ] || { echo "✗ built binary missing: $b" >&2; exit 1; }
done

# ---------------------------------------------------------------------------
# Assemble the .app
# ---------------------------------------------------------------------------
echo "→ assembling ${APP_BUNDLE}"
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}" "${APPEX_MACOS}" "${HELPERS_DIR}" "${DAEMON_XPC_MACOS}"
cp "${APP_BIN}" "${MACOS_DIR}/${APP_NAME}"
cp "${EXT_BIN}" "${APPEX_MACOS}/${EXT_NAME}"
cp "${CTL_BIN}" "${HELPERS_DIR}/${CTL_NAME}"
# Renderer asset-reference-extractor helper — same Contents/Helpers staging
# as wikictl so the host's deterministic resolver finds it in the signed app.
cp "${RENDERER_ASSET_HELPER_BIN}" "${HELPERS_DIR}/${RENDERER_ASSET_HELPER_NAME}"
# wikid daemon — bundled as an XPC service (Contents/XPCServices/wikid.xpc).
# The system manages its lifecycle: auto-launches on first
# NSXPCConnection(serviceName:), terminates after idle. No LaunchAgent plist,
# no launchctl, no stale-daemon races. Being a bundle means the provisioning
# profile embeds properly (codesign CLI can embed profiles in bundles), so
# the daemon can carry App Group + keychain entitlements — no AMFI kills, no
# TCC prompts. See plans/xpc-service-migration.md.
cp "${DAEMON_BIN}" "${DAEMON_XPC_MACOS}/${DAEMON_NAME}"
# Also drop a copy at build/wikictl for the Phase A gate to invoke directly.
cp "${CTL_BIN}" "${BUILD_DIR}/${CTL_NAME}"
# podcast-token-helper alongside wikictl (spawned via Process for transcript
# ingest). Optional — a toolchain/App-Store config that can't build the ObjC
# target just omits it, and podcast ingest surfaces a clear "not available" message.
if [ -x "${PODCAST_HELPER_BIN}" ]; then
  cp "${PODCAST_HELPER_BIN}" "${HELPERS_DIR}/${PODCAST_HELPER_NAME}"
else
  echo "  (${PODCAST_HELPER_NAME} not found at ${PODCAST_HELPER_BIN} — Apple Podcasts transcript ingest will be unavailable)"
fi
# bun runtime (resolved + validated above) — a nested Mach-O like
# podcast-token-helper, signed inside-out before the outer app.
cp "${BUN_BIN}" "${HELPERS_DIR}/${BUN_NAME}"
chmod +x "${HELPERS_DIR}/${BUN_NAME}"
# wikictl is a plain CLI with no Info.plist, so it can't read the App Group id
# the way the .app/.appex do. Drop a sidecar that WikiIdentifiers reads. It must
# NOT live in Contents/Helpers (a code location — codesign rejects unsigned
# plain files there), so the bundled copy goes in Contents/Resources; wikictl
# resolves it via ../Resources. The build/ copy sits beside build/wikictl for
# the Phase A gate. See Sources/WikiFSCore/WikiIdentifiers.swift.
write_id_sidecar () {
  cat > "$1/wiki-identifiers.env" <<EOF
WIKI_APP_GROUP_ID=${APP_GROUP}
WIKI_FILE_PROVIDER_ID=${EXT_BUNDLE_ID}
WIKI_DAEMON_SERVICE_ID=${DAEMON_BUNDLE_ID}
EOF
}
write_id_sidecar "${RESOURCES_DIR}"
write_id_sidecar "${BUILD_DIR}"
# The wikid daemon is a SANDBOXED bundled XPC service. It cannot read the outer
# app's Contents/Resources sidecar (outside its sandbox container), and a nested
# XPC service's Bundle.main custom Info.plist keys don't surface reliably — so
# without a sidecar it falls through to the group.org.sockpuppet.wiki default and
# reads the WRONG App Group container (empty registry → "No store for wikiID" at
# ingest; stale 1-provider agent config). Drop the sidecar into the daemon's OWN
# Contents/Resources, which it can always read; WikiIdentifiers resolves it via
# its executable's ../Resources candidate. MUST be written BEFORE `codesign
# wikid.xpc` so it's sealed into the daemon bundle. (#887 follow-up.)
mkdir -p "${DAEMON_XPC_CONTENTS}/Resources"
write_id_sidecar "${DAEMON_XPC_CONTENTS}/Resources"
# Copy identical reviewed extractor package resources into the app and wikid
# XPC. The reviewed packages (Defuddle, pdf2md, Docling Serve) MUST ship in
# both bundles: the compiled reviewed overlay admits only those bundled
# revisions, and the app bootstrap publishes them into the machine catalog on
# first launch. Without them the routes fail closed as Not installed. The
# signed feasibility fixture ships alongside them for the opt-in signed-XPC
# gate, with its fixture binary injected below.
EXTRACTOR_PACKAGES_SRC="ExtractorPackages"
APP_EXTRACTOR_PACKAGES="${RESOURCES_DIR}/ExtractorPackages"
DAEMON_EXTRACTOR_PACKAGES="${DAEMON_XPC_CONTENTS}/Resources/ExtractorPackages"
mkdir -p "${APP_EXTRACTOR_PACKAGES}" "${DAEMON_EXTRACTOR_PACKAGES}"
for package_dir in "${EXTRACTOR_PACKAGES_SRC}"/*; do
  [ -d "${package_dir}" ] || continue
  package_name="$(basename "${package_dir}")"
  cp -R "${package_dir}" "${APP_EXTRACTOR_PACKAGES}/"
  cp -R "${package_dir}" "${DAEMON_EXTRACTOR_PACKAGES}/"
  echo "  ✓ bundled extractor package ${package_name}"
done
# Stage the reviewed packages beside build/wikictl as well: the CLI's
# `extractor sync` discovery passes this directory as the reviewed overlay
# root (ReviewedExtractorPackages.bundledRoot(explicitRoot:)), so a bare
# `build/wikictl extractor sync <package>` finds declared packages even
# before the app has published them into the durable machine catalog.
# Idempotent: remove first so a package deleted from the tree disappears.
rm -rf "${BUILD_DIR}/ExtractorPackages"
cp -R "${EXTRACTOR_PACKAGES_SRC}" "${BUILD_DIR}/ExtractorPackages"
for package_root in \
  "${APP_EXTRACTOR_PACKAGES}/SignedWikiDExtractorFixture" \
  "${DAEMON_EXTRACTOR_PACKAGES}/SignedWikiDExtractorFixture"; do
  mkdir -p "${package_root}/bin"
  cp "${EXTRACTOR_FIXTURE_BIN}" "${package_root}/bin/extractor-process-fixture"
  chmod 500 "${package_root}/bin/extractor-process-fixture"
done
# Bundle the pdf2md PEP 723 script alongside wikictl so PdfExtractionService
# can spawn it at ingest time.
if [ -f "${PDF2MD_SRC}" ]; then
  cp "${PDF2MD_SRC}" "${HELPERS_DIR}/${PDF2MD_NAME}"
  cp "${PDF2MD_SRC}" "${BUILD_DIR}/${PDF2MD_NAME}"
else
  echo "  (pdf2md not found at ${PDF2MD_SRC} — skipping; PDF extraction will fall back to agent Read tool)"
fi
# Bundle the defuddle readability extractor (Node script run via the
# mise-managed bun at runtime). Used by DefuddleExtractionService for HTML
# article markdown+metadata.
if [ -f "${DEFUDDLE_SRC}" ]; then
  cp "${DEFUDDLE_SRC}" "${HELPERS_DIR}/${DEFUDDLE_NAME}"
  cp "${DEFUDDLE_SRC}" "${BUILD_DIR}/${DEFUDDLE_NAME}"
else
  echo "  (defuddle not found at ${DEFUDDLE_SRC} — skipping; HTML extraction will fall back to tag-based)"
fi
# Bundle the youtube-transcript PEP 723 script (spawned by
# YouTubeTranscriptService). Same shape as pdf2md/defuddle.
if [ -f "${YT_TRANSCRIPT_SRC}" ]; then
  cp "${YT_TRANSCRIPT_SRC}" "${HELPERS_DIR}/${YT_TRANSCRIPT_NAME}"
  cp "${YT_TRANSCRIPT_SRC}" "${BUILD_DIR}/${YT_TRANSCRIPT_NAME}"
else
  echo "  (youtube-transcript not found at ${YT_TRANSCRIPT_SRC} — skipping; YouTube transcript ingest will be unavailable)"
fi
# Bundle the podcast-transcript PEP 723 script (spawned by
# RSSPodcastTranscriptService). Fetches RSS <podcast:transcript> tags.
if [ -f "${POD_TRANSCRIPT_SRC}" ]; then
  cp "${POD_TRANSCRIPT_SRC}" "${HELPERS_DIR}/${POD_TRANSCRIPT_NAME}"
  cp "${POD_TRANSCRIPT_SRC}" "${BUILD_DIR}/${POD_TRANSCRIPT_NAME}"
else
  echo "  (podcast-transcript not found at ${POD_TRANSCRIPT_SRC} — skipping; podcast transcript ingest will fall back to FairPlay if available)"
fi
# Semantic vector search is now pure Swift (`VectorCosine` in WikiFSSearch —
# issue #628): no C extension to copy, no per-connection registration.
# Diagram formats are not bundled: they ship as reviewed renderer packages
# under RendererPackages/, imported per machine through Settings → Renderers.
# Vendored markdownlint (cosmetic markdown linter), bundled to a single
# self-contained IIFE. Copied as markdownlint.js so the loader's name/ext lookup
# is simple. Runs in a JavaScriptCore JSContext at save time — no Node at runtime.
MARKDOWNLINT_JS="Resources/markdownlint.bundle.js"
if [ -f "${MARKDOWNLINT_JS}" ]; then
  cp "${MARKDOWNLINT_JS}" "${RESOURCES_DIR}/markdownlint.js"
else
  echo "  (markdownlint.bundle.js not found at ${MARKDOWNLINT_JS} — markdown save-time auto-fix will be skipped)"
fi
# Bundled snapshot of the official ACP agent registry (#665) — the offline
# fallback for `ACPRegistryClient.loadAgents()` (served when both the cache
# and the live fetch fail). Cached at runtime under Application Support; this
# is the shipped-last-resort. Plain JSON, codesigned with the outer .app.
ACP_REGISTRY_JSON="Resources/acp-registry.json"
if [ -f "${ACP_REGISTRY_JSON}" ]; then
  cp "${ACP_REGISTRY_JSON}" "${RESOURCES_DIR}/acp-registry.json"
else
  echo "  (acp-registry.json not found at ${ACP_REGISTRY_JSON} — registry will fall back to the hardcoded catalog)"
fi
# MLX runtime — model dir + metallib, both downloaded on demand (gitignored),
# bundled into the .app. The metallib is REQUIRED: swift build can't build MLX's
# Metal shaders, so the prebuilt version-matched one (fetched by download.py) must
# ship next to the binary (MLX's loader finds it via the bundle Resources path).
if [ ! -d "Resources/all-MiniLM-L6-v2" ] || [ ! -f "Resources/mlx.metallib" ]; then
  if command -v uv >/dev/null 2>&1; then
    echo "  MLX runtime absent — running prepare step (tools/minilm-prepare/download.py) ..."
    ( cd tools/minilm-prepare && uv run python download.py )
  else
    echo "  (uv not found — skipping optional MLX runtime preparation)"
  fi
fi
if [ -d "Resources/all-MiniLM-L6-v2" ]; then
  echo "  Bundling all-MiniLM-L6-v2 ..."
  cp -r "Resources/all-MiniLM-L6-v2" "${RESOURCES_DIR}/all-MiniLM-L6-v2"
  cp -r "Resources/all-MiniLM-L6-v2" "${DAEMON_XPC_CONTENTS}/Resources/all-MiniLM-L6-v2"
fi
if [ -f "Resources/mlx.metallib" ]; then
  echo "  Bundling mlx.metallib ..."
  cp "Resources/mlx.metallib" "${RESOURCES_DIR}/mlx.metallib"
  cp "Resources/mlx.metallib" "${DAEMON_XPC_CONTENTS}/Resources/mlx.metallib"
  # MLX's C++ load_default_library searches for the metallib RELATIVE TO THE
  # BINARY (<binary_dir>/mlx.metallib, then <binary_dir>/Resources/mlx.metallib)
  # — NOT via NSBundle resource lookup. The binary lives in Contents/MacOS/, so
  # a Contents/Resources/mlx.metallib (the macOS-standard, properly-signed-as-a-
  # resource location) is NEVER found → MLX's default error handler calls exit()
  # and silently kills the app at first GPU use. A real file in Contents/MacOS/
  # breaks codesign (a metallib there is an unsigned code subobject), so symlink
  # it from next to the binary back into Resources. Metal's library loader follows
  # the symlink; codesign seals it by reference. (.build/debug already has the
  # metallib adjacent to the executable, which is why running it directly worked.)
  ln -sf "../Resources/mlx.metallib" "${MACOS_DIR}/mlx.metallib"
  ln -sf "../Resources/mlx.metallib" "${DAEMON_XPC_MACOS}/mlx.metallib"
fi

# SwiftPM module resources — the prompt .md files loaded at runtime via
# GeneratedPrompts in PromptLoader. Without these, the File Provider extension
# CRASHES on changeToken() / a daemon prompt request → SystemPrompt.defaultBody
# → Bundle.module → fatalError. That kills the File Provider extension or the
# wikid XPC service, breaking Finder actions or queue work respectively.
#
# We copy the Prompts/ directory directly into Contents/Resources/ (NOT the
# .bundle at the bundle root) because codesign rejects unsealed contents at
# the bundle root. PromptLoader.load() tries Bundle.main (which resolves to
# Contents/Resources/ in .app/.appex) before falling back to Bundle.module
# (which works in the SwiftPM .build context).
SPM_RESOURCE_BUNDLE="${BIN_DIR}/WikiFS_WikiFSCore.bundle"
# SwiftPM's bundle layout is toolchain-dependent: older toolchains emit
# resources directly inside the bundle (…/WikiFS_WikiFSCore.bundle/Prompts);
# Swift 6.4 emits macOS-style bundles (…/Contents/Resources/Prompts). Resolve
# whichever exists so the staging below works under both.
SPM_BUNDLE_RESOURCES="${SPM_RESOURCE_BUNDLE}"
if [ ! -d "${SPM_BUNDLE_RESOURCES}/Prompts" ] && [ -d "${SPM_RESOURCE_BUNDLE}/Contents/Resources" ]; then
  SPM_BUNDLE_RESOURCES="${SPM_RESOURCE_BUNDLE}/Contents/Resources"
fi
if [ -d "${SPM_BUNDLE_RESOURCES}/Prompts" ]; then
  mkdir -p "${APPEX_CONTENTS}/Resources" "${DAEMON_XPC_CONTENTS}/Resources"
  cp -R "${SPM_BUNDLE_RESOURCES}/Prompts" "${RESOURCES_DIR}/"
  cp -R "${SPM_BUNDLE_RESOURCES}/Prompts" "${APPEX_CONTENTS}/Resources/"
  cp -R "${SPM_BUNDLE_RESOURCES}/Prompts" "${DAEMON_XPC_CONTENTS}/Resources/"
  echo "  ✓ bundled prompt resources into app + extension + wikid XPC service"
else
  echo "  ⚠ SwiftPM resource bundle not found at ${SPM_RESOURCE_BUNDLE}" >&2
  echo "    Run 'make prompts' then rebuild." >&2
  exit 1
fi

# SwiftPM module bundles — every `Bundle.module` consumer in a packaged binary
# needs its `<Owner>_<Module>.bundle` inside the packaged bundle's Resources
# (the generated accessor looks in Bundle.main first). CordisLoader's
# ProductionProfileResolver resolves shipped profile bundles at app/daemon
# boot, so a missing WikiFS_CordisLoader.bundle trap-crashes the app at
# launch (EXC_BREAKPOINT in resource_bundle_accessor.swift). Copy every
# non-test module bundle from the SwiftPM products directory (same
# flat-vs-Contents/Resources layouts as above) into the app, the File
# Provider extension, and the wikid XPC service; codesign seals them as
# nested bundles.
stage_spm_bundles() {
  local dest="$1"
  local staged=0
  for bundle in "${BIN_DIR}"/*.bundle; do
    [ -d "${bundle}" ] || continue
    local name
    name="$(basename "${bundle}")"
    case "${name}" in
      *Tests*|*FuzzHarness*) continue ;;  # test-only targets
    esac
    # Idempotent: ${BUILD_DIR} is not wiped between builds (only the .app is),
    # so replace any previous copy rather than merging into it.
    rm -rf "${dest:?}/${name}"
    cp -R "${bundle}" "${dest}/" 2>/dev/null || continue
    staged=$((staged + 1))
  done
  echo "  ✓ staged ${staged} SwiftPM resource bundle(s) into ${dest}"
}
mkdir -p "${APPEX_CONTENTS}/Resources" "${DAEMON_XPC_CONTENTS}/Resources"
stage_spm_bundles "${RESOURCES_DIR}"
stage_spm_bundles "${APPEX_CONTENTS}/Resources"
APPEX_CORE_BUNDLE="${APPEX_CONTENTS}/Resources/$(basename "${SPM_RESOURCE_BUNDLE}")"
if [ ! -f "${APPEX_CORE_BUNDLE}/Prompts/system-prompt-default.md" ] &&
   [ ! -f "${APPEX_CORE_BUNDLE}/Contents/Resources/Prompts/system-prompt-default.md" ]; then
  echo "Error: File Provider extension is missing the embedded system prompt in ${APPEX_CORE_BUNDLE}" >&2
  exit 1
fi
stage_spm_bundles "${DAEMON_XPC_CONTENTS}/Resources"
# ...and beside build/wikictl. That copy is a bare executable with no Info.plist
# and no enclosing bundle, so `Bundle.module` resolves only against the
# executable's own directory — without the bundles here, the first dispatched
# command that builds the Cordis composition dies with
# "unable to find bundle named WikiFS_CordisLoader" (exit 133). Same source as
# the app/appex/daemon staging above, so the copies cannot diverge; build/ is
# not code-signed, so a plain cp -R is enough.
stage_spm_bundles "${BUILD_DIR}"

# RendererPackageGuide is a bounded WIKI_STATE.md reference, not a prompt.
# Copy it beside the prompts so app, extension, and wikid XPC Bundle.main
# lookups work after the built app is moved away from the originating .build
# directory. RendererPackageGuide retains Bundle.module as the SwiftPM/test
# fallback.
if [ -f "${SPM_BUNDLE_RESOURCES}/wiki-state-chat-reference.md" ]; then
  mkdir -p "${APPEX_CONTENTS}/Resources" "${DAEMON_XPC_CONTENTS}/Resources"
  cp "${SPM_BUNDLE_RESOURCES}/wiki-state-chat-reference.md" "${RESOURCES_DIR}/"
  cp "${SPM_BUNDLE_RESOURCES}/wiki-state-chat-reference.md" "${APPEX_CONTENTS}/Resources/"
  cp "${SPM_BUNDLE_RESOURCES}/wiki-state-chat-reference.md" "${DAEMON_XPC_CONTENTS}/Resources/"
  echo "  ✓ bundled renderer package guide into app + extension + wikid XPC service"
else
  echo "  ⚠ WIKI_STATE renderer reference not found at ${SPM_RESOURCE_BUNDLE}" >&2
  echo "    Rebuild WikiFSCore before packaging. WIKI_STATE rendering will fail at runtime." >&2
fi

[ -f "${APP_ICON}" ] && cp "${APP_ICON}" "${RESOURCES_DIR}/AppIcon.icns"

cat > "${CONTENTS}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>${APP_NAME}</string>
	<key>CFBundleDisplayName</key><string>${APP_NAME}</string>
	<key>CFBundleExecutable</key><string>${APP_NAME}</string>
	<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>${VERSION}</string>
	<key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
	<key>WIKIGitSHA</key><string>${GIT_SHA}</string>
	<key>WIKIGitCommitCount</key><string>${GIT_COMMIT_COUNT}</string>
	<key>WIKIBuildVersion</key><string>${BUILD_VERSION}</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
	<!-- Add from URL defaults scheme-less input to HTTPS, but honors an explicit
	     HTTP URL selected by the user. Because those hosts are not known at build
	     time, a fixed NSExceptionDomains allowlist cannot support this workflow. -->
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsArbitraryLoads</key><true/>
	</dict>
	<!-- Per-developer ids read at runtime by WikiIdentifiers (Bundle.main path).
	     WIKIDaemonServiceID is the name the app passes to
	     NSXPCConnection(serviceName:) — it MUST match wikid.xpc's
	     CFBundleIdentifier below or the daemon never launches. -->
	<key>WIKIAppGroupID</key><string>${APP_GROUP}</string>
	<key>WIKIFileProviderID</key><string>${EXT_BUNDLE_ID}</string>
	<key>WIKIDaemonServiceID</key><string>${DAEMON_BUNDLE_ID}</string>
	<!-- Internal pasteboard type for sidebar drag-and-drop onto the welcome
	     screen / detail view (#133). Conforms to public.item (NOT public.data):
	     WKWebView and its internal subviews auto-register broad types like
	     public.data and re-register them after load, which intercepts any
	     payload that conforms to public.data before SwiftUI's dropDestination
	     sees it. A sibling under public.item doesn't conform to those broad
	     types, so sidebar drags bubble past the WKWebView to the drop target. -->
	<key>UTExportedTypeDeclarations</key>
	<array>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>com.selfdrivingwiki.sidebar-item</string>
			<key>UTTypeDescription</key>
			<string>Self Driving Wiki sidebar item</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.item</string>
			</array>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>sdw-sidebar-item</string>
				</array>
			</dict>
		</dict>
	</array>
</dict>
</plist>
PLIST

# Appex Info.plist. CFBundlePackageType=XPC! and the NSExtension dict are what
# make macOS treat this bundle as a replicated File Provider extension.
cat > "${APPEX_CONTENTS}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>${EXT_NAME}</string>
	<key>CFBundleDisplayName</key><string>Self Driving Wiki File Provider</string>
	<key>CFBundleExecutable</key><string>${EXT_NAME}</string>
	<key>CFBundleIdentifier</key><string>${EXT_BUNDLE_ID}</string>
	<key>CFBundlePackageType</key><string>XPC!</string>
	<key>CFBundleShortVersionString</key><string>${VERSION}</string>
	<key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
	<key>NSExtension</key>
	<dict>
		<key>NSExtensionPointIdentifier</key><string>com.apple.fileprovider-nonui</string>
		<key>NSExtensionPrincipalClass</key><string>FileProviderExtension</string>
		<key>NSExtensionFileProviderSupportsEnumeration</key><true/>
		<key>NSExtensionFileProviderDocumentGroup</key><string>${APP_GROUP}</string>
		<key>NSExtensionFileProviderEnabledByDefault</key><true/>
	</dict>
	<!-- Read at runtime by WikiIdentifiers (Bundle.main path) in the extension. -->
	<key>WIKIAppGroupID</key><string>${APP_GROUP}</string>
</dict>
</plist>
PLIST

# wikid.xpc Info.plist. CFBundlePackageType=XPC! and the XPCService dict make
# the system treat this bundle as an on-demand XPC service. ServiceType=
# Application launches ONE instance per connecting app and ties its lifetime
# to that app — the service terminates when the app exits (or on idle). This
# is what we want: the daemon must NOT survive app quit. NOTE: ServiceType
# controls instancing/lifetime only. The daemon runs UN-sandboxed (see
# DAEMON_ENTITLEMENTS below — no com.apple.security.app-sandbox) because it must
# spawn user-configured agent CLIs at arbitrary paths, which App Sandbox forbids.
cat > "${DAEMON_XPC_CONTENTS}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>${DAEMON_BUNDLE_ID}</string>
	<key>CFBundleExecutable</key><string>${DAEMON_NAME}</string>
	<key>CFBundleName</key><string>wikid</string>
	<key>CFBundlePackageType</key><string>XPC!</string>
	<key>CFBundleShortVersionString</key><string>${VERSION}</string>
	<key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
	<!-- App Group / File Provider ids, read by WikiIdentifiers via -->
	<!-- Bundle.main.object(forInfoDictionaryKey:). MUST match the app + -->
	<!-- appex plists (lines ~351/409) — as a bundled XPC service the -->
	<!-- daemon's Bundle.main is wikid.xpc, so without these it falls -->
	<!-- through to the group.org.sockpuppet.wiki default and reads the -->
	<!-- WRONG App Group container ("No store for wikiID …" at ingest). -->
	<key>WIKIAppGroupID</key><string>${APP_GROUP}</string>
	<key>WIKIFileProviderID</key><string>${EXT_BUNDLE_ID}</string>
	<key>WIKIDaemonServiceID</key><string>${DAEMON_BUNDLE_ID}</string>
	<key>XPCService</key>
	<dict>
		<key>ServiceType</key>
		<string>Application</string>
	</dict>
</dict>
</plist>
PLIST

# ---------------------------------------------------------------------------
# Verify the bundled-helper contract (before codesign)
# ---------------------------------------------------------------------------
# Everything above assembles the bundle; this asserts the runtime contract the
# host's HelpersLocation resolver and the agent prompts depend on. `set -e`
# already fails a hard `cp` error, but nothing asserts the RESULT: a refactor
# that makes a copy conditional (or drops it) would otherwise ship a bundle
# where wikictlDirectory falls back to an empty Helpers dir, agent prompts
# advertise a "trusted absolute invocation" that does not exist, and daemon-run
# wikictl writes stop reaching the app. Fail the build instead.
MISSING_BUNDLE_FILES=0
require_bundled_file () {
  # $1 = path inside the bundle, $2 = human label, $3 = "exec" to also require
  # the executable bit. Compiled Mach-O helpers must be executable; PEP 723
  # scripts (pdf2md, defuddle, …) are spawned via their interpreter and may
  # legitimately be non-executable, so those pass existence only.
  if [ ! -f "$1" ]; then
    echo "❌ required bundle file missing: $2 ($1)"
    MISSING_BUNDLE_FILES=1
  elif [ "${3:-}" = "exec" ] && [ ! -x "$1" ]; then
    echo "❌ required bundle file not executable: $2 ($1)"
    MISSING_BUNDLE_FILES=1
  fi
}

# Unconditional compiled helpers — the host spawns these by exact name from
# Contents/Helpers (HelpersLocation candidate 1).
require_bundled_file "${HELPERS_DIR}/${CTL_NAME}" "wikictl CLI" exec
require_bundled_file "${HELPERS_DIR}/${RENDERER_ASSET_HELPER_NAME}" \
  "renderer asset-reference-extractor helper" exec
# bun is an unconditional compiled helper: ACP JS-adapter ingestion is broken
# without it, so the copy is unconditional and so is this assertion.
require_bundled_file "${HELPERS_DIR}/${BUN_NAME}" "bun runtime (ACP ingestion)" exec
# The build/ wikictl copy is BOTH a live HelpersLocation candidate (resolved
# cwd-relative by the daemon in dev runs) and the Phase A gate's direct
# invocation target — same contract as the bundled copy.
require_bundled_file "${BUILD_DIR}/${CTL_NAME}" "build/wikictl gate copy" exec
# App-Group sidecars: wikictl (a bare CLI with no Info.plist) and the sandboxed
# wikid.xpc resolve the App Group through these. A missing sidecar falls
# through to the upstream author's default container — wrong registry, wrong
# config (#887 follow-up).
require_bundled_file "${RESOURCES_DIR}/wiki-identifiers.env" \
  "app wiki-identifiers sidecar"
require_bundled_file "${DAEMON_XPC_CONTENTS}/Resources/wiki-identifiers.env" \
  "wikid.xpc wiki-identifiers sidecar"
require_bundled_file "${BUILD_DIR}/wiki-identifiers.env" \
  "build/ wiki-identifiers sidecar"

# Optional-by-design helpers: each copy above is conditional on its source
# existing (intentional degradation, announced with a notice). Mirror the SAME
# condition here so a broken copy of an expected helper fails the build, while
# an intentionally skipped helper stays a notice, never an error.
if [ -x "${PODCAST_HELPER_BIN}" ]; then
  require_bundled_file "${HELPERS_DIR}/${PODCAST_HELPER_NAME}" \
    "podcast-token-helper" exec
fi
if [ -f "${PDF2MD_SRC}" ]; then
  require_bundled_file "${HELPERS_DIR}/${PDF2MD_NAME}" "pdf2md script"
fi
if [ -f "${DEFUDDLE_SRC}" ]; then
  require_bundled_file "${HELPERS_DIR}/${DEFUDDLE_NAME}" "defuddle script"
fi
if [ -f "${YT_TRANSCRIPT_SRC}" ]; then
  require_bundled_file "${HELPERS_DIR}/${YT_TRANSCRIPT_NAME}" \
    "youtube-transcript script"
fi
if [ -f "${POD_TRANSCRIPT_SRC}" ]; then
  require_bundled_file "${HELPERS_DIR}/${POD_TRANSCRIPT_NAME}" \
    "podcast-transcript script"
fi

if [ "${MISSING_BUNDLE_FILES}" != "0" ]; then
  echo "❌ bundle helper verification failed — refusing to sign an incomplete .app"
  exit 1
fi
echo "✓ bundled helper contract verified (wikictl, helpers, sidecars)"

# ---------------------------------------------------------------------------
# Codesign
# ---------------------------------------------------------------------------
# Identity precedence (#746):
#   * release (CONFIG=release): SIGN_IDENTITY env (Makefile passes
#     DIST_IDENTITY) → DIST_IDENTITY from signing/local.config → ad-hoc ("-").
#     Does NOT fall back to DEV_IDENTITY — a release built with the Apple
#     Development cert is the bug this fixes (#746); notarytool rejects it and
#     Gatekeeper rejects it on other machines. Ad-hoc "-" is the only fallback
#     (and `make sign` then re-signs the outer app with Developer ID + hardened
#     runtime + timestamp for notarization).
#   * debug/local (CONFIG=debug): SIGN_IDENTITY env (Makefile passes
#     DEV_IDENTITY) → DEV_IDENTITY from signing/local.config → ad-hoc ("-").
#     No DIST_IDENTITY fallback — a local debug build must never silently pick
#     up the distribution cert.
# See plans/fix-signing-cert.md.
if [ "${CONFIG}" = "release" ]; then
  IDENTITY="${SIGN_IDENTITY:-${DIST_IDENTITY:--}}"
else
  IDENTITY="${SIGN_IDENTITY:-${DEV_IDENTITY:--}}"
fi
if [ "${IDENTITY}" != "-" ] && ! security find-identity -v -p codesigning 2>/dev/null | grep -qF "${IDENTITY}"; then
  echo "  (identity '${IDENTITY}' not in keychain — falling back to ad-hoc)"
  IDENTITY="-"
fi

REAL_SIGNING=0
if [ "${IDENTITY}" != "-" ] && [ -f "${APP_PROFILE}" ] && [ -f "${EXT_PROFILE}" ]; then
  REAL_SIGNING=1
fi

# This Mac's Provisioning UDID — the value the Apple portal registers devices
# by (NOT the Hardware UUID `ioreg` reports). Read once, lazily, because it
# costs a system_profiler call. See plans/signing.md.
THIS_UDID=""
this_udid () {
  if [ -z "${THIS_UDID}" ]; then
    THIS_UDID="$(system_profiler SPHardwareDataType 2>/dev/null \
      | awk -F': ' '/Provisioning UDID/{print $2}' | tr -d '[:space:]')"
    THIS_UDID="${THIS_UDID:-none}"
  fi
  printf '%s' "${THIS_UDID}"
}

# profile_usable <profile-path> <expected application-identifier>
#
# 0 when the profile can actually sign on THIS machine: it is issued for the
# expected App ID, authorizes the App Group we put in the entitlements, and
# lists this Mac as a provisioned device. An entitlement the embedded profile
# does not authorize is not a soft failure — AMFI SIGKILLs the process at exec,
# far from this cause. `signing/preflight.sh` repairs the profile set (expiry
# included); this is the last-line check before we bake one in.
profile_usable () {
  local prof="$1" appid="$2" plist
  [ -f "${prof}" ] || return 1
  plist="$(security cms -D -i "${prof}" 2>/dev/null)" || return 1
  case "${plist}" in *"<string>${appid}</string>"*) ;; *) return 1 ;; esac
  case "${plist}" in *"<string>${APP_GROUP}</string>"*) ;; *) return 1 ;; esac
  case "${plist}" in *"<string>$(this_udid)</string>"*) ;; *) return 1 ;; esac
  return 0
}

if [ "${REAL_SIGNING}" = "1" ]; then
  # Generate entitlements from the resolved identifiers. Each entitlement MUST be
  # a subset of what the embedded profile authorizes, or AMFI SIGKILLs at exec.
  echo "→ generating entitlements (team ${TEAM_ID}, group ${APP_GROUP})"
  cat > "${APP_ENTITLEMENTS}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.application-identifier</key>
	<string>${TEAM_ID}.${BUNDLE_ID}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>${TEAM_ID}</string>
	<!-- App Group container holds the SQLite DB shared with the sandboxed File
	     Provider extension. The app accesses it via a LITERAL path (see
	     DatabaseLocation.appGroupContainerDirectory), but WITHOUT this entitlement
	     macOS treats the group container as "another app's data" and shows a
	     "would like to access data from other apps" privacy prompt at every cold
	     launch — which also holds the app in the background until dismissed. The
	     app's provisioning profile already authorizes this group. -->
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${APP_GROUP}</string>
	</array>
	<!-- Shared keychain access group so the wikid XPC service (bundled
	     at Contents/XPCServices/wikid.xpc) can read the ACP/Extraction/Zotero
	     secrets this app wrote. The access group MUST begin with the Team ID
	     prefix; the provisioning profile authorizes the <TEAM_ID>.* wildcard.
	     The same group string is baked into KeychainSecretStore at build time
	     (tools/keychaingen → GeneratedKeychain.swift) and into the generated
	     wikid entitlements below. See plans/keychain-sharing.md. -->
	<key>keychain-access-groups</key>
	<array>
		<string>${KEYCHAIN_ACCESS_GROUP}</string>
	</array>
</dict>
</plist>
PLIST
  cat > "${EXT_ENTITLEMENTS}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.application-identifier</key>
	<string>${TEAM_ID}.${EXT_BUNDLE_ID}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>${TEAM_ID}</string>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${APP_GROUP}</string>
	</array>
</dict>
</plist>
PLIST
  cat > "${DAEMON_ENTITLEMENTS}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.application-identifier</key>
	<string>${TEAM_ID}.${DAEMON_BUNDLE_ID}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>${TEAM_ID}</string>
	<!-- UN-sandboxed, like the main app. The daemon's core job is spawning
	     USER-CONFIGURED agent CLIs (claude-acp via mise-managed bun, opencode from
	     Homebrew, custom provider binaries) that live at arbitrary paths anywhere
	     on the system. App Sandbox confines a process to its own .xpc bundle +
	     container, so a sandboxed daemon can execute NONE of them (not even the
	     mise-managed bun, which lives outside the app bundle) → ingestion
	     is impossible. It also can't reach the SHARED App Group container: inside
	     the sandbox \`homeDirectoryForCurrentUser\` is the sandbox home, so the
	     literal container path lands in an empty sandbox-local dir with no wikis
	     ("No store for wikiID"). Un-sandboxing restores both. This reverts the
	     app-sandbox that the #887 XPC migration added; the daemon still reaches
	     the shared DB via the App Group container and secrets via the keychain
	     access group — same boundaries the un-sandboxed app already uses.
	     \`com.apple.security.app-sandbox\` is intentionally ABSENT. -->
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${APP_GROUP}</string>
	</array>
	<key>keychain-access-groups</key>
	<array>
		<string>${KEYCHAIN_ACCESS_GROUP}</string>
	</array>
</dict>
</plist>
PLIST
  echo "→ embedding provisioning profiles"
  cp "${APP_PROFILE}" "${CONTENTS}/embedded.provisionprofile"
  cp "${EXT_PROFILE}" "${APPEX_CONTENTS}/embedded.provisionprofile"
  # Embed the daemon profile when it is usable on this machine (same pattern as
  # the appex profile — codesign embeds it into the .xpc bundle, which AMFI
  # checks at exec). A profile that exists but does NOT authorize this App ID +
  # App Group + Mac is worse than none: the entitlements below would then exceed
  # what the profile grants, and AMFI SIGKILLs the daemon at launch instead of
  # merely denying it the keychain.
  DAEMON_PROFILE_OK=0
  if profile_usable "${DAEMON_PROFILE}" "${TEAM_ID}.${DAEMON_BUNDLE_ID}"; then
    DAEMON_PROFILE_OK=1
    cp "${DAEMON_PROFILE}" "${DAEMON_XPC_CONTENTS}/embedded.provisionprofile"
  else
    # LOUD warning: without a usable daemon profile the App Group + keychain
    # entitlements below can't be signed in, so the fallback signs the .xpc
    # WITHOUT entitlements. The daemon can then still reach the App Group
    # container by literal path (it is un-sandboxed) but NOT the shared
    # keychain — so agent credentials read back empty, failing far from this
    # cause. `make signing-repair` provisions it; see signing/README.md.
    if [ -f "${DAEMON_PROFILE}" ]; then
      echo "⚠️  ${DAEMON_PROFILE} does not cover ${TEAM_ID}.${DAEMON_BUNDLE_ID}"
      echo "⚠️  + ${APP_GROUP} on this Mac — ignoring it."
    else
      echo "⚠️  ${DAEMON_PROFILE} missing."
    fi
    echo "⚠️  wikid.xpc will be signed WITHOUT entitlements (no shared keychain)."
    echo "⚠️  Run 'make signing-repair' to provision it."
  fi

  # Inside-out: sign nested Mach-O (the wikictl helper + the .appex) first, then
  # the outer app. wikictl needs no entitlements — it's an un-sandboxed helper
  # writing user-owned App Group files, launched by the un-sandboxed app.
  # NOTE: do NOT add keychain-access-groups here to let `wikictl extractor
  # sync` read the shared keychain directly. Restricted entitlements on a bare
  # Mach-O require an embedded provisioning profile, and a profile cannot
  # embed in a bare executable — AMFI SIGKILLs the helper at exec ("No
  # matching profile found"; verified 2026-09-21). The sync command instead
  # defers the API-key check to the entitled host that drains the job
  # (app / wikid.xpc).
  echo "→ codesign wikictl helper (${IDENTITY})"
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    "${HELPERS_DIR}/${CTL_NAME}"
  # Renderer asset-reference-extractor helper — nested Mach-O, same
  # inside-out signing discipline as wikictl (sealed before the outer app).
  echo "→ codesign renderer asset-reference-extractor helper (${IDENTITY})"
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    "${HELPERS_DIR}/${RENDERER_ASSET_HELPER_NAME}"
  # wikid XPC service — sign the BUNDLE (not the bare Mach-O). With the
  # embedded provisioning profile + entitlements, the daemon can access the
  # App Group container + shared keychain WITHOUT TCC prompts or AMFI kills.
  # Inside-out: sign wikid.xpc BEFORE the outer app (same as the .appex).
  echo "→ codesign extractor process fixtures (${IDENTITY})"
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    "${APP_EXTRACTOR_PACKAGES}/SignedWikiDExtractorFixture/bin/extractor-process-fixture"
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    "${DAEMON_EXTRACTOR_PACKAGES}/SignedWikiDExtractorFixture/bin/extractor-process-fixture"
  echo "→ codesign wikid.xpc (${IDENTITY})"
  if [ "${DAEMON_PROFILE_OK}" = "1" ]; then
    codesign --force --timestamp=none \
      --entitlements "${DAEMON_ENTITLEMENTS}" \
      --sign "${IDENTITY}" \
      "${DAEMON_XPC}"
  else
    # No daemon profile → ad-hoc sign without entitlements (dev fallback).
    codesign --force --timestamp=none \
      --identifier "${DAEMON_BUNDLE_ID}" \
      --sign "${IDENTITY}" \
      "${DAEMON_XPC}"
  fi
  # pdf2md is a plain script bundled in Helpers/ — must also be signed, or the
  # outer app's seal fails ("code object is not signed at all").
  if [ -f "${HELPERS_DIR}/${PDF2MD_NAME}" ]; then
    codesign --force --timestamp=none --sign "${IDENTITY}" \
      "${HELPERS_DIR}/${PDF2MD_NAME}"
  fi
  # defuddle is a plain script bundled in Helpers/ — must also be signed, or the
  # outer app's seal fails ("code object is not signed at all"). bun reads the
  # file; signing is for the seal (same reason as pdf2md above).
  if [ -f "${HELPERS_DIR}/${DEFUDDLE_NAME}" ]; then
    codesign --force --timestamp=none --sign "${IDENTITY}" \
      "${HELPERS_DIR}/${DEFUDDLE_NAME}"
  fi
  # youtube-transcript — same plain-script signing as pdf2md/defuddle.
  if [ -f "${HELPERS_DIR}/${YT_TRANSCRIPT_NAME}" ]; then
    codesign --force --timestamp=none --sign "${IDENTITY}" \
      "${HELPERS_DIR}/${YT_TRANSCRIPT_NAME}"
  fi
  # podcast-transcript — same plain-script signing.
  if [ -f "${HELPERS_DIR}/${POD_TRANSCRIPT_NAME}" ]; then
    codesign --force --timestamp=none --sign "${IDENTITY}" \
      "${HELPERS_DIR}/${POD_TRANSCRIPT_NAME}"
  fi
  # podcast-token-helper is a nested Mach-O — sign it before the outer app (same
  # inside-out discipline as wikictl). Only present in a feature-on build.
  if [ -f "${HELPERS_DIR}/${PODCAST_HELPER_NAME}" ]; then
    codesign --force --timestamp=none --sign "${IDENTITY}" \
      "${HELPERS_DIR}/${PODCAST_HELPER_NAME}"
  fi
  # bun runtime — nested Mach-O, signed inside-out (same discipline).
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    "${HELPERS_DIR}/${BUN_NAME}"
  echo "→ codesign appex (${IDENTITY})"
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    --entitlements "${EXT_ENTITLEMENTS}" \
    "${APPEX}"
  echo "→ codesign app (${IDENTITY})"
  codesign --force --timestamp=none --sign "${IDENTITY}" \
    --entitlements "${APP_ENTITLEMENTS}" \
    "${APP_BUNDLE}"
  echo "✓ built + signed ${APP_BUNDLE} (real identity, File Provider enabled)"
else
  echo "→ ad-hoc codesign (File Provider extension will NOT load)"
  codesign --force --sign - "${HELPERS_DIR}/${CTL_NAME}"
  codesign --force --sign - --identifier "${DAEMON_BUNDLE_ID}" "${DAEMON_XPC}"
  if [ -f "${HELPERS_DIR}/${PDF2MD_NAME}" ]; then
    codesign --force --sign - "${HELPERS_DIR}/${PDF2MD_NAME}"
  fi
  if [ -f "${HELPERS_DIR}/${DEFUDDLE_NAME}" ]; then
    codesign --force --sign - "${HELPERS_DIR}/${DEFUDDLE_NAME}"
  fi
  if [ -f "${HELPERS_DIR}/${YT_TRANSCRIPT_NAME}" ]; then
    codesign --force --sign - "${HELPERS_DIR}/${YT_TRANSCRIPT_NAME}"
  fi
  if [ -f "${HELPERS_DIR}/${POD_TRANSCRIPT_NAME}" ]; then
    codesign --force --sign - "${HELPERS_DIR}/${POD_TRANSCRIPT_NAME}"
  fi
  if [ -f "${HELPERS_DIR}/${PODCAST_HELPER_NAME}" ]; then
    codesign --force --sign - "${HELPERS_DIR}/${PODCAST_HELPER_NAME}"
  fi
  codesign --force --sign - "${HELPERS_DIR}/${BUN_NAME}"
  codesign --force --sign - "${APPEX}"
  codesign --force --sign - "${APP_BUNDLE}"
  echo "✓ built ${APP_BUNDLE} (${CONFIG}, v${VERSION} (${BUILD_VERSION}), ad-hoc)"
fi
