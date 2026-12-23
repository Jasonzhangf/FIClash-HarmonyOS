#!/usr/bin/env bash
set -euo pipefail

# The sqlite3 native-asset hook sees the OHOS Flutter target as Linux and
# tries to compile third_party/sqlite3 with the host compiler. The HAP already
# carries libsqlite3.so in ohos/entry/libs, so the OHOS branch registers a
# system-link code asset for it instead of compiling. Skipping the hook (as an
# earlier patch did) left NativeAssetsManifest.json empty and the app crashed
# at startup with "No available native assets".
PUB_CACHE="${PUB_CACHE:-$HOME/.pub-cache}"
package_dir="$(find "$PUB_CACHE/hosted/pub.dev" -maxdepth 1 -type d -name 'sqlite3-3.*' | sort | tail -n 1)"
if [ -z "$package_dir" ]; then
  echo "sqlite3 package not found under $PUB_CACHE" >&2
  exit 1
fi
hook="$package_dir/hook/build.dart"
python3 - "$hook" <<'PY'
import sys

path = sys.argv[1]
text = open(path).read()

begin_marker = "// flclash-ohos-sqlite3-hook: begin"
end_marker = "// flclash-ohos-sqlite3-hook: end"
legacy_block = """    final compiler = input.config.code.cCompiler?.compiler.path.toLowerCase();
    if (compiler != null &&
        (compiler.contains('openharmony') || compiler.contains('ohos'))) {
      return;
    }
"""

# Drop a previous marker-wrapped block.
while begin_marker in text:
    start = text.index(begin_marker)
    end = text.find(end_marker, start)
    if end == -1:
        raise SystemExit(f"unterminated {begin_marker} block in {path}")
    end += len(end_marker)
    if text[end:end + 1] == "\n":
        end += 1
    text = text[:start] + text[end:]

# Drop the legacy unmarked skip block.
if legacy_block in text:
    text = text.replace(legacy_block, "", 1)

needle = "    if (!input.config.buildCodeAssets) {\n      return;\n    }\n"
if needle not in text:
    raise SystemExit(f"unexpected sqlite3 hook layout: insertion point missing in {path}")

block = begin_marker + """
    final compiler = input.config.code.cCompiler?.compiler.path.toLowerCase();
    if (compiler != null &&
        (compiler.contains('openharmony') || compiler.contains('ohos'))) {
      output.assets.code.add(
        CodeAsset(
          package: package,
          name: name,
          linkMode: DynamicLoadingSystem(Uri.parse('libsqlite3.so')),
        ),
      );
      return;
    }
""" + end_marker + "\n"

text = text.replace(needle, needle + block, 1)
open(path, "w").write(text)
PY

if ! grep -q "DynamicLoadingSystem(Uri.parse('libsqlite3.so'))" "$hook"; then
  echo "sqlite3 OHOS hook self-check failed: DynamicLoadingSystem asset missing in $hook" >&2
  exit 1
fi
if grep -q "openharmony" "$hook" && python3 - "$hook" <<'PY'
import sys, re
text = open(sys.argv[1]).read()
m = re.search(r"if \(compiler != null &&\s*\(compiler\.contains\('openharmony'\) \|\| compiler\.contains\('ohos'\)\)\) \{\s*return;\s*\}", text)
sys.exit(0 if m else 1)
PY
then
  echo "sqlite3 OHOS hook self-check failed: old return-only branch still present in $hook" >&2
  exit 1
fi
echo "patched $hook"
