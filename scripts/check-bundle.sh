#!/usr/bin/env bash
# Checks that an app bundle with an engine (scripts/build-app.sh --engine)
# runs on its own: the conformance tests against the bundled adapter and the
# app's --engine-smoke-test run under a sandbox profile that denies every
# read of _engine/, _deps/ and Swift build outputs, as on a Mac without
# the build trees. SwiftPM resource bundles must resolve inside the app.
#
#   scripts/check-bundle.sh [APP]   # default: dist/Glims.app
#
# Writes only to a temporary folder; HOME points there too.
# GLIMS_ADAPTER_ROOT selects the matching conformance runner when the app was
# built with isolated adapter outputs; use the same value for both commands.
# GLIMS_BUILD_DIR likewise identifies a custom Swift build directory.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/dist/Glims.app}"
ADAPTER="$APP/Contents/Frameworks/libglimsengine.dylib"
[[ -f "$ADAPTER" ]] || { echo "error: $APP has no engine; build it with scripts/build-app.sh --engine GIMP_REF" >&2; exit 1; }
ADAPTER_ROOT="${GLIMS_ADAPTER_ROOT:-$ROOT/_engine/adapter}"
[[ "$ADAPTER_ROOT" == /* ]] || { echo "error: GLIMS_ADAPTER_ROOT must be an absolute directory." >&2; exit 2; }
# Resolve shared worktree symlinks and escape profile strings. Isolated
# adapter outputs are development inputs too, and must stay inaccessible.
PROFILE="$(python3 - "$APP" "$ROOT/_engine" "$ROOT/_deps" "$ADAPTER_ROOT" "$ROOT/.build" "${GLIMS_BUILD_DIR:-$ROOT/.build}" <<'PY_PROFILE'
import json
from pathlib import Path
import sys
app = Path(sys.argv[1]).resolve()
inputs = [Path(path).resolve() for path in sys.argv[2:]]
if any(app.is_relative_to(path) for path in inputs):
    sys.exit("error: the app is inside a build tree the check makes unreadable")
subpaths = " ".join("(subpath " + json.dumps(str(path), ensure_ascii=False) + ")" for path in inputs)
print("(version 1)\n(allow default)\n(deny file-read* file-write* " + subpaths + ")")
PY_PROFILE
)"

TESTS="$(ls -t "$ADAPTER_ROOT"/*/glims-engine-tests 2>/dev/null | head -1)"
[[ -n "$TESTS" ]] || { echo "error: no conformance test binary; run scripts/build-adapter.sh first" >&2; exit 1; }
DUOTONE_TESTS="$(dirname "$TESTS")/glims-duotone-preservation-tests"
[[ -x "$DUOTONE_TESTS" ]] || { echo "error: no matching Duotone test binary; run scripts/build-adapter.sh first" >&2; exit 1; }
DUOTONE_EXPORT_TESTS="$(dirname "$TESTS")/glims-duotone-export-tests"
[[ -x "$DUOTONE_EXPORT_TESTS" ]] || { echo "error: no matching Duotone export test binary; run scripts/build-adapter.sh first" >&2; exit 1; }
COMPOSITE_TESTS="$(dirname "$TESTS")/glims-psd-composite-tests"
[[ -x "$COMPOSITE_TESTS" ]] || { echo "error: no matching Photoshop composite test binary; run scripts/build-adapter.sh first" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/glims-check-bundle.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/tests"
# The test binary lives in _engine/; run a copy so the sandbox can deny it.
cp "$TESTS" "$WORK/glims-engine-tests"
cp "$DUOTONE_TESTS" "$WORK/glims-duotone-preservation-tests"
cp "$DUOTONE_EXPORT_TESTS" "$WORK/glims-duotone-export-tests"
cp "$COMPOSITE_TESTS" "$WORK/glims-psd-composite-tests"
mkdir -p "$WORK/duotone/home" "$WORK/duotone/cache"
mkdir -p "$WORK/duotone-export/home" "$WORK/duotone-export/cache"
mkdir -p "$WORK/psd-composite/home" "$WORK/psd-composite/cache"


status=0
echo "==> Python plug-in imports against the bundled runtime"
python_versions=("$APP"/Contents/lib/Python.framework/Versions/[0-9]*)
if sandbox-exec -p "$PROFILE" env -i HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK" \
     PYTHONHOME="${python_versions[0]}" GI_TYPELIB_PATH="$APP/Contents/lib/girepository-1.0" XDG_DATA_DIRS="$APP/Contents/share" \
     "$APP/Contents/MacOS/python3" -s -P -B - "$APP/Contents" <<'PY_IMPORT'
import importlib.util
import marshal
from pathlib import Path
import sys

import gi
gi.require_version("Gimp", "3.0")
gi.require_version("GLibUnix", "2.0")
gi.require_version("GioUnix", "2.0")
from gi.repository import Gimp, GLibUnix, GioUnix

contents = Path(sys.argv[1]).resolve()
caches = sorted(Path(sys.base_prefix).resolve().rglob("__pycache__/*.pyc"))
assert Path(gi.__cached__).resolve() in caches, "Bundled gi bytecode missing"
for path in caches:
    source = Path(importlib.util.source_from_cache(str(path)))
    cache = path.read_bytes()
    header = importlib.util.MAGIC_NUMBER + (3).to_bytes(4, "little") + importlib.util.source_hash(source.read_bytes())
    assert cache[:16] == header, f"Invalid source-checked bytecode in {path}"
    assert marshal.loads(cache[16:]).co_filename == str(source.relative_to(contents)), path
PY_IMPORT
then
  echo "-- loaded GIMP bindings with relocatable source-checked bytecode"
else
  echo "!! bundled Python plug-in import check failed"
  status=1
fi

echo "==> Conformance tests against the bundled adapter (build trees unreadable)"
if sandbox-exec -p "$PROFILE" env HOME="$WORK/home" TMPDIR="$WORK" \
     "$WORK/glims-engine-tests" "$ADAPTER" "$WORK/tests" "$ROOT/Engine/tests/fixtures" > "$WORK/tests.log" 2>&1; then
  echo "-- $(grep -c '^ok' "$WORK/tests.log") checks passed"
else
  grep -E '^FAIL' "$WORK/tests.log" || tail -20 "$WORK/tests.log"
  echo "!! the conformance tests failed against the bundle"
  status=1
fi
if grep -q -E "$ROOT/_(engine|deps)" "$WORK/tests.log"; then
  echo "!! the engine still looked for files in the build trees:"
  grep -E "$ROOT/_(engine|deps)" "$WORK/tests.log" | head -5
  status=1
fi

echo "==> Duotone preservation against the bundled adapter (build trees unreadable)"
if sandbox-exec -p "$PROFILE" env HOME="$WORK/duotone/home" XDG_CACHE_HOME="$WORK/duotone/cache" TMPDIR="$WORK" \
     "$WORK/glims-duotone-preservation-tests" "$ADAPTER" "$WORK/duotone" "$ROOT/Engine/tests/fixtures" > "$WORK/duotone.log" 2>&1; then
  echo "-- $(grep -c '^ok' "$WORK/duotone.log") checks passed"
else
  grep -E '^FAIL' "$WORK/duotone.log" || tail -20 "$WORK/duotone.log"
  echo "!! the Duotone preservation checks failed against the bundle"
  status=1
fi
if grep -q -E "$ROOT/_(engine|deps)" "$WORK/duotone.log"; then
  echo "!! Duotone preservation looked for files in the build trees"
  status=1
fi

echo "==> Duotone export against the bundled adapter (build trees unreadable)"
if sandbox-exec -p "$PROFILE" env HOME="$WORK/duotone-export/home" XDG_CACHE_HOME="$WORK/duotone-export/cache" TMPDIR="$WORK" \
     "$WORK/glims-duotone-export-tests" "$ADAPTER" "$WORK/duotone-export" "$ROOT/Engine/tests/fixtures" > "$WORK/duotone-export.log" 2>&1; then
  echo "-- $(grep -c '^ok' "$WORK/duotone-export.log") checks passed"
else
  grep -E '^FAIL' "$WORK/duotone-export.log" || tail -20 "$WORK/duotone-export.log"
  echo "!! the Duotone export checks failed against the bundle"
  status=1
fi
if grep -q -E "$ROOT/_(engine|deps)" "$WORK/duotone-export.log"; then
  echo "!! Duotone export looked for files in the build trees"
  status=1
fi

echo "==> Photoshop composite import against the bundled adapter (build trees unreadable)"
if sandbox-exec -p "$PROFILE" env HOME="$WORK/psd-composite/home" XDG_CACHE_HOME="$WORK/psd-composite/cache" TMPDIR="$WORK" \
     "$WORK/glims-psd-composite-tests" "$ADAPTER" "$WORK/psd-composite" "$ROOT/Engine/tests/fixtures" > "$WORK/psd-composite.log" 2>&1; then
  echo "-- $(grep -c '^ok' "$WORK/psd-composite.log") checks passed"
else
  grep -E '^FAIL' "$WORK/psd-composite.log" || tail -20 "$WORK/psd-composite.log"
  echo "!! the Photoshop composite checks failed against the bundle"
  status=1
fi
if grep -q -E "$ROOT/_(engine|deps)" "$WORK/psd-composite.log"; then
  echo "!! Photoshop composite import looked for files in the build trees"
  status=1
fi

echo "==> The app's engine smoke test (build trees unreadable)"
if sandbox-exec -p "$PROFILE" env -u GLIMS_ENGINE_LIBRARY HOME="$WORK/home" TMPDIR="$WORK" \
     "$APP/Contents/MacOS/Glims" --engine-smoke-test > "$WORK/smoke.log" 2>&1; then
  echo "-- $(grep -c '^ok' "$WORK/smoke.log") checks passed"
else
  grep -E '^FAIL' "$WORK/smoke.log" || tail -20 "$WORK/smoke.log"
  echo "!! the app's engine smoke test failed against the bundle"
  status=1
fi

echo "==> Exact locale override seed and native discovery checks"
if ! python3 -I "$ROOT/scripts/test-startup-override-seeds.py" "$APP"; then
  echo "!! the bundled locale override seed checks failed"
  status=1
fi

echo "==> Exact preferred-language list seed and native discovery checks"
if ! python3 -I "$ROOT/scripts/test-startup-localized-seeds.py" "$APP"; then
  echo "!! the bundled preferred-language seed checks failed"
  status=1
fi

exit "$status"
