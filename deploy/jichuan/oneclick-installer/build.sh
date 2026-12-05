#!/bin/bash
# Build the one-click installer with the C# compiler that ships with Windows (.NET Framework 4.x).
#   ./build.sh        v1: Claude Code installer -> dist/jichuan-claude-installer.exe (copied into frontend/public/downloads/)
#   ./build.sh card   v2: OpenCode desktop installer (/define:CARD) -> dist/jichuan-ai-setup.exe (not copied anywhere; release is a separate step)
set -euo pipefail
cd "$(dirname "$0")"
FW=/c/Windows/Microsoft.NET/Framework64/v4.0.30319
mkdir -p dist
MODE="${1:-v1}"
if [ "$MODE" = "card" ]; then
  OUT=dist/jichuan-ai-setup.exe
  DEFS=(-define:CARD)
  MANIFEST=src/app.card.manifest
  EXTRA=("$(cygpath -w src/CardInstaller.cs)" "$(cygpath -w src/CardUi.cs)")
else
  OUT=dist/jichuan-claude-installer.exe
  DEFS=()
  MANIFEST=src/app.manifest
  EXTRA=()
fi
"$FW/csc.exe" -nologo -target:winexe -optimize+ -platform:anycpu -codepage:65001 "${DEFS[@]+"${DEFS[@]}"}" \
  -out:"$(cygpath -w "$OUT")" \
  -win32manifest:"$(cygpath -w "$MANIFEST")" \
  -win32icon:"$(cygpath -w assets/jichuan.ico)" \
  -r:System.Web.Extensions.dll -r:System.IO.Compression.dll -r:System.IO.Compression.FileSystem.dll \
  -r:System.Windows.Forms.dll -r:System.Drawing.dll \
  "$(cygpath -w src/Program.cs)" "$(cygpath -w src/Installer.cs)" "$(cygpath -w src/Util.cs)" "${EXTRA[@]+"${EXTRA[@]}"}"
ls -la "$OUT"
sha256sum "$OUT"
if [ "$MODE" != "card" ] && [ -z "${NO_COPY:-}" ]; then
  # The console serves the exe same-origin (KeysView "一键安装" downloads it under a coded name).
  cp "$OUT" ../../../frontend/public/downloads/jichuan-claude-installer.exe
fi
