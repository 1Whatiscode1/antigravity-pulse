#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET_DIR="${HOME}/.gemini/config/plugins/antigravity-pulse"

if [[ ! -f "${REPO_ROOT}/dist/server.mjs" || ! -f "${REPO_ROOT}/dist/index.html" ]]; then
  echo "Building Antigravity Pulse..."
  (
    cd "${REPO_ROOT}"
    if [[ ! -d "node_modules" ]]; then
      npm install
    fi
    npm run build
  )
fi

echo "Installing Antigravity Pulse to ${TARGET_DIR} ..."
mkdir -p "${TARGET_DIR}/dist" "${TARGET_DIR}/assets" "${TARGET_DIR}/skills/pulse"

cp "${REPO_ROOT}/plugin.json" "${TARGET_DIR}/plugin.json"
cp "${REPO_ROOT}/mcp_config.json" "${TARGET_DIR}/mcp_config.json"
cp "${REPO_ROOT}/assets/logo.svg" "${TARGET_DIR}/assets/logo.svg"
cp "${REPO_ROOT}/skills/pulse/SKILL.md" "${TARGET_DIR}/skills/pulse/SKILL.md"
cp "${REPO_ROOT}/dist/server.mjs" "${TARGET_DIR}/dist/server.mjs"
cp "${REPO_ROOT}/dist/index.html" "${TARGET_DIR}/dist/index.html"

echo "Installed! Open Antigravity App -> Side Pane '+' -> Pulse."
