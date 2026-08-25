#!/bin/sh
set -e

# Builds the @ohos-ports/playwright-core 1.62.1 artifact: downloads the
# upstream playwright source from GitHub, applies the HarmonyOS patches in
# ./patchs/ to the playwright-core sources, rebuilds playwright-core and
# repackages it under the @ohos-ports scope. The version is kept identical
# to the upstream playwright-core release so that npm alias overrides and
# version ranges resolve correctly.

VERSION=1.62.1

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$SCRIPT_DIR"

SOURCE="playwright-$VERSION"
ARTIFACT="playwright-core-$VERSION"

# --- stage 1: fetch and patch the upstream source ---

echo "==> downloading playwright $VERSION source"
curl -fsSL --retry 5 --retry-delay 2 \
  "https://github.com/microsoft/playwright/archive/refs/tags/v${VERSION}.zip" \
  -o "$SOURCE.zip"

# GitHub source archives extract to playwright-<version>/.
rm -rf "$SOURCE"
if ! command -v unzip >/dev/null; then
  # The dockerharmony image does not always ship unzip; get it from
  # harmonybrew (setup-tools.sh already configured the tap).
  brew install -y unzip
fi
unzip -q "$SOURCE.zip"
rm "$SOURCE.zip"
cd "$SOURCE"

echo "==> applying patches"
for patch in ../patchs/*.patch; do
  echo "patch -p1 < $(basename "$patch")"
  patch -p1 < "$patch"
done

# --- stage 2: install dependencies and build playwright-core ---

# The browser downloader and electron binary download are irrelevant for the
# playwright-core build and do not work on openharmony; skip them.
echo "==> installing build dependencies"
PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 PLAYWRIGHT_SKIP_BROWSER_GC=1 \
  ELECTRON_SKIP_BINARY_DOWNLOAD=1 npm ci --no-audit --no-fund

# Upstream vite uses the lightningcss native binding, for which no
# openharmony build is published. Pin lightningcss to the @ohos-ports port:
# `npm install` with an alias spec rewrites the package-lock.json entry so
# that npm ci installs the port. npm ignores package.json overrides for
# locked trees, and --no-save does not rewrite the lock, so the install runs
# with --save and the temporary package.json edit is reverted right after.
echo "==> pinning lightningcss to @ohos-ports/lightningcss"
cp package.json package.json.orig
PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 PLAYWRIGHT_SKIP_BROWSER_GC=1 \
  ELECTRON_SKIP_BINARY_DOWNLOAD=1 \
  npm install --no-audit --no-fund \
  "lightningcss@npm:@ohos-ports/lightningcss@1.32.0"
mv package.json.orig package.json

# The vite/rolldown native bindings ship unsigned; on openharmony dlopen
# rejects them, so sign all .node bindings before building the web bundles.
echo "==> signing the openharmony native bindings"
for file in $(find node_modules -name "*.node" \( -path "*openharmony*" -o -name "*ohos*" \) 2>/dev/null); do
  if binary-sign-tool display-sign -inFile "$file" 2>&1 | grep -q "code signature is not found"; then
    binary-sign-tool sign -selfSign 1 -inFile "$file" -outFile "$file.signed" > /dev/null 2>&1
    mv "$file.signed" "$file"
    echo "signed: $file"
  fi
done

# npm_package_version feeds the trace-viewer version stamp; npm sets it for
# `npm run` builds, and running build.js directly must provide it.
echo "==> building playwright-core"
npm_package_version="$VERSION" node utils/build/build.js

# The ohos entry re-exports playwright-core through the bare specifier (it is
# the only form the source-level import can take; a relative path would make
# esbuild inline the whole entry instead of leaving it external). Rewrite it
# to a relative path so the entry resolves to this package itself under any
# install layout (npm alias override or direct @ohos-ports install).
echo "==> rewriting the ohos entry to a self-contained require"
sed -i 's|require("playwright-core")|require("../../index.js")|g' \
  packages/playwright-core/lib/ohos/index.js

# --- stage 3: package the renamed playwright-core ---

echo "==> packaging $ARTIFACT"
cd packages/playwright-core
npm pack --ignore-scripts > /dev/null
cd "$SCRIPT_DIR"
rm -rf "$ARTIFACT"
mkdir -p "$ARTIFACT"
tar -zxf "$SOURCE/packages/playwright-core/playwright-core-$VERSION.tgz" \
  -C "$ARTIFACT" --strip-components=1
rm "$SOURCE/packages/playwright-core/playwright-core-$VERSION.tgz"

# The source keeps the upstream package name so that `npm ci` stays in sync
# with the workspace lockfile; the artifact is renamed here.
sed -i 's|"name": "playwright-core"|"name": "@ohos-ports/playwright-core"|' "$ARTIFACT/package.json"

echo "==> done: $ARTIFACT"
