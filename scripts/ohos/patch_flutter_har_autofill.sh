#!/bin/sh
# The Flutter OHOS embedding calls HarmonyOS-only autoFillManager APIs that the
# OpenHarmony SDK does not export. Replace those references with local
# interfaces and stub the fill request so the embedding compiles.
set -eu

FLUTTER_ROOT="${1:-${FLUTTER_ROOT:-}}"
if [ -z "$FLUTTER_ROOT" ]; then
  echo "usage: $0 <flutter-root>  (or set FLUTTER_ROOT)" >&2
  exit 2
fi

ENGINE="$FLUTTER_ROOT/bin/cache/artifacts/engine"
if [ ! -d "$ENGINE" ]; then
  echo "missing engine artifacts: $ENGINE" >&2
  exit 1
fi

patch_file() {
  file="$1"
  if [ ! -f "$file" ]; then
    return 0
  fi
  if grep -q 'OpenHarmonyAutoFillCallback' "$file"; then
    return 0
  fi
  python3 - "$file" <<'PY'
import sys

path = sys.argv[1]
text = open(path).read()

text = text.replace(
    "interface AutoFillManagerViewData {",
    """interface OpenHarmonyFillFailureResult {
  errCode: number;
}

interface OpenHarmonyAutoFillCallback {
  onSuccess(viewData: AutoFillManagerViewData): void;
  onFailure(result: OpenHarmonyFillFailureResult): void;
}

interface OpenHarmonySaveRequest {
  viewData: AutoFillManagerViewData;
}

interface AutoFillManagerViewData {""",
    1,
)
text = text.replace("autoFillManager.AutoFillType", "number")
text = text.replace("autoFillManager.ViewData", "AutoFillManagerViewData")
text = text.replace("autoFillManager.AutoFillTriggerType", "number")
text = text.replace("autoFillManager.FillRequest", "Object")
text = text.replace("autoFillManager.AutoFillCallback", "OpenHarmonyAutoFillCallback")
text = text.replace("autoFillManager.FillFailureResult", "OpenHarmonyFillFailureResult")
text = text.replace("autoFillManager.SaveRequest", "OpenHarmonySaveRequest")

start = text.find("    const fillRequest = {")
end = text.find("    }\n  }\n\n  static requestAutoSave", start)
if start != -1 and end != -1:
    text = (
        text[:start]
        + "    Log.w(TAG, 'requestAutoFill is not available on this SDK');\n"
        + "    onFailure(-1);\n"
        + text[end + len("    }\n"):]
    )

text = text.replace(
    "autoFillManager.requestAutoSave(uiContext, saveRequest, napiCallback);",
    "autoFillManager.requestAutoSave(uiContext, napiCallback);",
)
open(path, "w").write(text)
PY
}

patch_har() {
  har="$1"
  if ! tar tzf "$har" 2>/dev/null | grep -q 'OhosAutoFillHelper.ets'; then
    return 0
  fi
  if tar xzf "$har" -O package/src/main/ets/plugin/editing/OhosAutoFillHelper.ets 2>/dev/null \
    | grep -q 'OpenHarmonyAutoFillCallback'; then
    return 0
  fi
  work="$(mktemp -d)"
  tar xzf "$har" -C "$work"
  patch_file "$work/package/src/main/ets/plugin/editing/OhosAutoFillHelper.ets"
  (cd "$work" && tar czf "$har.patched" package)
  mv "$har.patched" "$har"
  rm -rf "$work"
}

patch_file "$FLUTTER_ROOT/engine/src/flutter/shell/platform/ohos/flutter_embedding/flutter/src/main/ets/plugin/editing/OhosAutoFillHelper.ets"

for har in "$ENGINE"/ohos-*/flutter.har "$ENGINE"/ohos-*/flutter_embedding_*.har; do
  [ -f "$har" ] || continue
  patch_har "$har"
done

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
if [ -d "$repo_root/ohos/oh_modules" ]; then
  rm -rf "$repo_root"/ohos/oh_modules/.ohpm/@ohos+flutter_ohos*
  rm -f "$repo_root/ohos/oh_modules/@ohos/flutter_ohos"
fi
