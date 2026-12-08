#!/usr/bin/env bash

set -euo pipefail

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'warning: %s\n' "$*" >&2; }
note() { printf '%s\n' "$*" >&2; }

PROJECT_ARG=""
PKG=""
BIN=""
PROFILE="debug"
EXTRA_CARGO=()
RUN_ARGS=""
ENVS=()
NO_BUILD=0
NO_RUNIN=0
ASK_ARGS=0
GLOBAL_CFG=0
START_DIR="$PWD"

while (($#)); do
  case "$1" in
    -p|--package) PKG="${2?--package needs a value}"; shift 2 ;;
    --package=*)  PKG="${1#--package=}"; shift ;;
    -b|--bin)     BIN="${2?--bin needs a value}"; shift 2 ;;
    --bin=*)      BIN="${1#--bin=}"; shift ;;
    --release)    PROFILE="release"; shift ;;
    --profile)    PROFILE="${2?--profile needs a value}"; shift 2 ;;
    --profile=*)  PROFILE="${1#--profile=}"; shift ;;
    --features)   EXTRA_CARGO+=(--features "${2?--features needs a value}"); shift 2 ;;
    --features=*) EXTRA_CARGO+=(--features "${1#--features=}"); shift ;;
    --target)     EXTRA_CARGO+=(--target "${2?--target needs a value}"); shift 2 ;;
    --target=*)   EXTRA_CARGO+=(--target "${1#--target=}"); shift ;;
    --cargo-arg)  EXTRA_CARGO+=("${2?--cargo-arg needs a value}"); shift 2 ;;
    --run-args)   RUN_ARGS="${2?--run-args needs a value}"; shift 2 ;;
    --run-args=*) RUN_ARGS="${1#--run-args=}"; shift ;;
    --env)        ENVS+=("${2?--env needs KEY=VALUE}"); shift 2 ;;
    --env=*)      ENVS+=("${1#--env=}"); shift ;;
    --no-build)   NO_BUILD=1; shift ;;
    --no-runin)   NO_RUNIN=1; shift ;;
    --ask-args)   ASK_ARGS=1; shift ;;
    --global)     GLOBAL_CFG=1; shift ;;
    -h|--help)    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 && !/^#/ {exit}' "$0"; exit 0 ;;
    -*)           die "unknown flag: $1" ;;
    *)            [[ -z "$PROJECT_ARG" ]] || die "unexpected argument: $1"
                  PROJECT_ARG="$1"; shift ;;
  esac
done

command -v cargo  >/dev/null || die "cargo not found in PATH (install rustup or 'pacman -S rust')"
command -v python3 >/dev/null || die "python3 not found (needed to edit TOML)"

# Find the debug adapter binary. Arch ships lldb-dap; Debian/Ubuntu ship
# versioned names like lldb-dap-19, and old LLVM used lldb-vscode.
find_adapter() {
  local c
  for c in lldb-dap lldb-vscode; do
    command -v "$c" >/dev/null 2>&1 && { printf '%s' "$c"; return 0; }
  done
  # versioned fallbacks, newest first
  for c in $(ls /usr/bin/lldb-dap-* /usr/bin/lldb-vscode-* 2>/dev/null | sort -t- -k3 -n -r); do
    printf '%s' "$(basename "$c")"; return 0
  done
  return 1
}
ADAPTER_BIN="$(find_adapter || true)"
[[ -n "$ADAPTER_BIN" ]] || die "lldb-dap not found (install: pacman -S lldb)"

abs() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }
rel_from() { python3 -c 'import os,sys; print(os.path.relpath(os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])))' "$1" "$2"; }

# ---------- 1. Locate the project directory (the one with Cargo.toml) ----------
if [[ -n "$PROJECT_ARG" ]]; then
  [[ -e "$PROJECT_ARG" ]] || die "does not exist: $PROJECT_ARG"
  dir="$(abs "$PROJECT_ARG")"
  [[ -d "$dir" ]] || dir="$(dirname "$dir")"
else
  dir="$START_DIR"
fi
PROJ_DIR="$dir"
if [[ ! -f "$PROJ_DIR/Cargo.toml" ]]; then
  # walk up like cargo does
  probe="$PROJ_DIR"
  while [[ "$probe" != "/" && ! -f "$probe/Cargo.toml" ]]; do probe="$(dirname "$probe")"; done
  [[ -f "$probe/Cargo.toml" ]] || die "no Cargo.toml found in $PROJ_DIR or any parent directory"
  PROJ_DIR="$probe"
fi
note "manifest:  $PROJ_DIR/Cargo.toml"

# ---------- 2. Ask cargo for bins (only debug/release targets we care about) ----------
meta_file="$(mktemp)"
trap 'rm -f "$meta_file"' EXIT

CARGO_ARGS=()
[[ -n "$PKG" ]] && CARGO_ARGS+=(-p "$PKG")
[[ -n "$BIN" ]] && CARGO_ARGS+=(--bin "$BIN")

cargo metadata --no-deps --format-version 1 --manifest-path "$PROJ_DIR/Cargo.toml" \
  > "$meta_file" 2>/dev/null || die "cargo metadata failed for $PROJ_DIR/Cargo.toml"

# note: target-directory may be custom
TARGET_DIR="$(python3 - "$meta_file" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
print(m["target_directory"])
PY
)"

# list of "<package>\t<bin name>" produced by the selected crates
BINS_TAB="$(python3 - "$meta_file" "$PKG" "$BIN" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
pkg_filter, bin_filter = sys.argv[2], sys.argv[3]
members = set(m.get("workspace_members", []))
rows = []
for p in m["packages"]:
    if p["id"] not in members:
        continue                       # skip path deps outside the workspace
    if pkg_filter and p["name"] != pkg_filter:
        continue
    for t in p["targets"]:
        if "bin" not in t["kind"]:
            continue
        if bin_filter and t["name"] != bin_filter:
            continue
        rows.append(f"{p['name']}\t{t['name']}")
print("\n".join(rows))
PY
)"
[[ -n "$BINS_TAB" ]] || die "no binary targets found${PKG:+ in package $PKG}${BIN:+ named $BIN}"
note "bins:      $(printf '%s' "$BINS_TAB" | cut -f2 | paste -sd' ')"
note "adapter:   $ADAPTER_BIN"

# ---------- 3. Build ----------
if ((NO_BUILD)); then
  note "build:     skipped (--no-build)"
else
  build_cmd=(cargo build --manifest-path "$PROJ_DIR/Cargo.toml")
  [[ -n "$PKG" ]] && build_cmd+=(-p "$PKG")
  [[ -n "$BIN" ]] && build_cmd+=(--bin "$BIN")
  [[ "$PROFILE" != "debug" ]] && build_cmd+=(--profile "$PROFILE")
  (( ${#EXTRA_CARGO[@]} )) && build_cmd+=("${EXTRA_CARGO[@]}")
  note "build:     ${build_cmd[*]}"
  if ! "${build_cmd[@]}"; then
    die "build failed — fix the errors and run the script again"
  fi
fi

# ---------- 4. Match bins to files on disk ----------
# UI will be target/<profile>/<bin>, except custom profiles sit under their own dir
# and --target <triple> puts things in target/<triple>/<profile>/.
files_tab="$(python3 - "$TARGET_DIR" "$PROFILE" <<'PY'
import os, sys
root, profile = sys.argv[1], sys.argv[2]
found = []
for dirpath, dirnames, filenames in os.walk(root):
    # prune: only look at */<profile>/ (any depth, to survive --target <triple> dirs)
    rel = os.path.relpath(dirpath, root)
    parts = [] if rel == "." else rel.split(os.sep)
    if parts and parts[-1] != profile:
        continue
    if "deps" in parts:
        continue
    for f in filenames:
        fp = os.path.join(dirpath, f)
        if not os.path.isfile(fp) or not os.access(fp, os.X_OK):
            continue
        if "." in f and not f.endswith((".exe", ".")):
            # src name may contain dots; only reject obvious artifacts
            if any(f.endswith(ext) for ext in (".d", ".rlib", ".so", ".rmeta", ".json")):
                continue
        found.append((os.path.getmtime(fp), f, fp))
found.sort(reverse=True)
print("\n".join(f"{n}\t{p}" for _, n, p in found))
PY
)"

RESOLVED_TAB="$(
printf '%s\n' "$BINS_TAB" | while IFS=$'\t' read -r pkgname binname; do
  [[ -z "$binname" ]] && continue
  path=""
  exe="$binname"
  if [[ -n "${files_tab:-}" ]]; then
    # exact basename match (bin name could also differ from file name on exotic setups)
    line="$(printf '%s\n' "$files_tab" | awk -F'\t' -v n="$exe" '$1==n {print; exit}')"
    [[ -n "$line" ]] && path="${line#*$'\t'}"
  fi
  printf '%s\t%s\t%s\n' "$pkgname" "$binname" "${path}"
done
)"
MISSING="$(printf '%s\n' "$RESOLVED_TAB" | awk -F'\t' '$3=="" {print $2}' | paste -sd' ')"
[[ -z "$MISSING" ]] || die "no executable found for: $MISSING (did the build succeed? is --profile/--target right?)"

# ---------- 5. Write .helix/languages.toml ----------
if ((GLOBAL_CFG)); then
  HELIX_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/helix"
else
  HELIX_DIR="$START_DIR/.helix"
fi
LANG_TOML="$HELIX_DIR/languages.toml"
mkdir -p "$HELIX_DIR"

# relative paths for the TOML (done in bash to keep the python part simple)
if ((GLOBAL_CFG)); then
  # Global config: Helix reads it from any CWD, but relative program paths are
  # resolved against that CWD — absolute paths are the only sane choice here.
  RESOLVED_REL_TAB="$RESOLVED_TAB"
else
  RESOLVED_REL_TAB="$(
  printf '%s\n' "$RESOLVED_TAB" | while IFS=$'\t' read -r pkgname binname path; do
    printf '%s\t%s\t%s\n' "$pkgname" "$binname" "$(rel_from "$path" "$START_DIR")"
  done
  )"
fi
FIRST_BIN_REL="$(printf '%s\n' "$RESOLVED_REL_TAB" | head -1 | cut -f3)"

RESOLVED_REL_TAB="$RESOLVED_REL_TAB" FIRST_BIN_REL="$FIRST_BIN_REL" RUN_ARGS="$RUN_ARGS" \
LANG_TOML="$LANG_TOML" NO_RUNIN="$NO_RUNIN" ADAPTER_BIN="$ADAPTER_BIN" ASK_ARGS="$ASK_ARGS" \
HX_ENVS="$(IFS=$'\n'; printf '%s' "${ENVS[*]-}")" python3 - <<'PYEOF'
import json, os, re, shlex, sys

lang_toml = os.environ["LANG_TOML"]
first_rel = os.environ["FIRST_BIN_REL"]
run_args = shlex.split(os.environ.get("RUN_ARGS", ""))
no_runin = os.environ.get("NO_RUNIN") == "1"
ask_args = os.environ.get("ASK_ARGS") == "1"

envs = {}
for line in filter(None, os.environ.get("HX_ENVS", "").splitlines()):
    if "=" not in line:
        sys.stderr.write(f"warning: --env without '=': {line}\n")
        continue
    k, v = line.split("=", 1)
    envs[k.strip()] = v

rows = []
for line in filter(None, os.environ.get("RESOLVED_REL_TAB", "").splitlines()):
    pkg, binname, rel = line.split("\t")
    rows.append((pkg, binname, rel))

def toml_str(s):
    return json.dumps(s, ensure_ascii=False)

def args_line(program, with_runin, ask=False):
    parts = [f'type = "lldb"', f'program = {toml_str(program)}']
    if ask:
        # Helix substitutes the prompted string for {0} BEFORE the JSON reaches
        # lldb-dap, and lldb then splits it like an interactive console line:
        #   --serve 8080 "a b"   ->  ["--serve", "8080", "a b"]
        # Do NOT wrap {0} in quotes here — that would glue everything into a
        # single argument. `set --` before the setting name keeps a value that
        # starts with a dash from being parsed as a flag of `settings`.
        parts.append(
            'initCommands = [' + toml_str('settings set -- target.run-args {0}') + ']'
        )
    # In the "ask args" template the prompted string IS the argument list, so
    # baked --run-args would be shadowed by lldb's `target.run-args` anyway.
    if run_args and not ask:
        parts.append("args = [" + ", ".join(toml_str(a) for a in run_args) + "]")
    if envs:
        parts.append("env = [" + ", ".join(toml_str(f"{k}={v}") for k, v in envs.items()) + "]")
    if with_runin:
        parts.append("runInTerminal = true")
    return "{ " + ", ".join(parts) + " }"

templates = []
for pkg, binname, rel in rows:
    name = "launch " + binname
    t = f'name = {toml_str(name)}\nrequest = "launch"\nargs = {args_line(rel, False)}\n'
    if not no_runin:
        t += f'\n[[language.debugger.templates]]\nname = {toml_str(name + " (terminal)")}\nrequest = "launch"\nargs = {args_line(rel, True)}\n'
    if ask_args:
        t += (
            f'\n[[language.debugger.templates]]\nname = {toml_str(name + " (ask args)")}\n'
            f'request = "launch"\ncompletion = ["Program arguments (empty = none)"]\n'
            f'args = {args_line(rel, False, ask=True)}\n'
        )
    templates.append(t)

body = "\n".join(
    "[[language.debugger.templates]]\n" + t for t in templates
)

snippet = f'''# >>> hx-rust-debug (auto-generated) >>>
# Generated by hx-rust-debug. Re-running the script rewrites this section.
# NOTE: a custom [language.debugger] table FULLY replaces Helix's built-in
# lldb-dap config (transport/command and the stock templates), so the whole
# block is repeated here.

[[language]]
name = "rust"

[language.debugger]
name = "lldb-dap"
transport = "stdio"
command = {json.dumps(os.environ["ADAPTER_BIN"], ensure_ascii=False)}

{body}
# <<< hx-rust-debug <<<
'''

old = ""
if os.path.exists(lang_toml):
    with open(lang_toml, encoding="utf-8") as f:
        old = f.read()

BEGIN = "# >>> hx-rust-debug (auto-generated) >>>"
END = "# <<< hx-rust-debug <<<"
new = re.sub(re.escape(BEGIN) + r".*?" + re.escape(END) + r"\n?", "", old, flags=re.S).rstrip()
new = (new + "\n\n" if new else "") + snippet

try:
    import tomllib
    tomllib.loads(new)
except ModuleNotFoundError:
    pass
except Exception as e:
    sys.stderr.write(f"error: generated invalid TOML, file left unchanged: {e}\n")
    sys.exit(1)

with open(lang_toml, "w", encoding="utf-8") as f:
    f.write(new)

print(f"first={first_rel}")
PYEOF

note ""
if ((GLOBAL_CFG)); then
  note "done. In Helix (from any directory):"
  note "  1) hx   (templates are now in $LANG_TOML, absolute program paths)"
else
  note "done. In Helix:"
  note "  1) open $START_DIR  (cd $START_DIR && hx)"
fi
note "  2) Space G b — toggle a breakpoint, Space G l -> pick a 'launch ...' template"
note "  3) program output shows in the status line and in :log-open"

# Helix validates the global and the workspace languages.toml as ONE config: a schema
# error in either disables both, silently (unless you notice the startup warning).
# Ask Helix itself whether it can parse them.
if command -v hx >/dev/null 2>&1; then
  hx_err="$( (cd "${PROJ_DIR:-$START_DIR}" && hx --health languages 2>&1 >/dev/null) | grep -a -i 'parsing\|missing field\|expected' || true)"
  if [[ -n "$hx_err" ]]; then
    warn "Helix cannot parse your language config — it will fall back to the STOCK config"
    warn "and you will see the built-in 'binary' template instead of these templates:"
    printf '%s\n' "$hx_err" | sed 's/^/         /' >&2
    warn "Check $LANG_TOML and ${XDG_CONFIG_HOME:-$HOME/.config}/helix/languages.toml"
    warn "(run dev/check-helix-config.sh for a full report)"
  fi
fi
