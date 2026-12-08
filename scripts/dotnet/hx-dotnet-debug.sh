#!/usr/bin/env bash

set -euo pipefail

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'warning: %s\n' "$*" >&2; }
note() { printf '%s\n' "$*" >&2; }

PROJECT_ARG=""
RUN_ARGS=""
CONFIG="Debug"
NO_BUILD=0
ENVS=()
RID=""
START_DIR="$PWD"

while (($#)); do
  case "$1" in
    --run-args)   RUN_ARGS="${2?--run-args needs a value}"; shift 2 ;;
    --run-args=*) RUN_ARGS="${1#--run-args=}"; shift ;;
    --config)     CONFIG="${2?--config needs a value}"; shift 2 ;;
    --config=*)   CONFIG="${1#--config=}"; shift ;;
    --no-build)   NO_BUILD=1; shift ;;
    --rid)        RID="${2?--rid needs a value}"; shift 2 ;;
    --rid=*)      RID="${1#--rid=}"; shift ;;
    --env)        ENVS+=("${2?--env needs KEY=VALUE}"); shift 2 ;;
    --env=*)      ENVS+=("${1#--env=}"); shift ;;
    -h|--help)    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 && !/^#/ {exit}' "$0"; exit 0 ;;
    -*)           die "unknown flag: $1" ;;
    *)            [[ -z "$PROJECT_ARG" ]] || die "unexpected argument: $1"
                  PROJECT_ARG="$1"; shift ;;
  esac
done

command -v dotnet  >/dev/null || die "dotnet not found in PATH (need the SDK: pacman -S dotnet-sdk)"
command -v python3 >/dev/null || die "python3 not found (needed to edit TOML)"

abs() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }
rel_from() { python3 -c 'import os,sys; print(os.path.relpath(os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])))' "$1" "$2"; }

if [[ -n "$PROJECT_ARG" ]]; then
  [[ -e "$PROJECT_ARG" ]] || die "does not exist: $PROJECT_ARG"
  if [[ -d "$PROJECT_ARG" ]]; then
    shopt -s nullglob; CANDIDATES=("$PROJECT_ARG"/*.csproj); shopt -u nullglob
  else
    CANDIDATES=("$PROJECT_ARG")
  fi
else
  shopt -s nullglob; CANDIDATES=(./*.csproj); shopt -u nullglob
fi
((${#CANDIDATES[@]})) || die "*.csproj not found. Pass a project: $(basename "$0") path/to/App.csproj"
((${#CANDIDATES[@]} == 1)) || die "several csproj found (${CANDIDATES[*]}) — pick one explicitly"

CSPROJ="$(abs "${CANDIDATES[0]}")"
PROJ_DIR="$(dirname "$CSPROJ")"
PROJECT_NAME="$(basename "$CSPROJ" .csproj)"
note "project:   $PROJECT_NAME  ($CSPROJ)"

shopt -s nocasematch
if ! grep -q '<OutputType>[[:space:]]*\(Exe\|WinExe\)' "$CSPROJ"; then
  shopt -u nocasematch
  warn "no <OutputType>Exe in $PROJECT_NAME — a library? launch may not work"
else
  shopt -u nocasematch
fi

tfm_list_of() {
  local json v
  json="$(dotnet msbuild "$CSPROJ" -getProperty:TargetFramework\;TargetFrameworks -nologo 2>/dev/null || true)"
  v="$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
p = d.get("Properties", {})
tfms = (p.get("TargetFrameworks") or "").strip()
tf = (p.get("TargetFramework") or "").strip()
print(tfms or tf)
' 2>/dev/null || true)"
  if [[ -z "$v" ]]; then
    v="$(sed -n 's/.*<TargetFrameworks[^>]*>\([^<]*\)<.*/\1/p' "$CSPROJ" | paste -sd';')"
    [[ -n "$v" ]] || v="$(sed -n 's/.*<TargetFramework>\([^<]*\)<.*/\1/p' "$CSPROJ")"
  fi
  printf '%s' "$v"
}

TFMS="$(tfm_list_of)"
[[ -n "$TFMS" ]] || die "cannot determine TargetFramework of $CSPROJ"
TFM="$(printf '%s' "$TFMS" | tr ';' '\n' | grep -v '^$' | sort -V | tail -1)"
note "tfm:       $TFM${TFMS:+  (all: $TFMS)}"

if ((NO_BUILD)); then
  note "build:     skipped (--no-build)"
else
  build_args=(-c "$CONFIG" -f "$TFM")
  [[ -n "$RID" ]] && build_args+=(-r "$RID")
  note "build:     dotnet build ${build_args[*]}"
  if ! dotnet build "$CSPROJ" "${build_args[@]}" -nologo -v:q; then
    die "build failed — fix the errors and run the script again"
  fi
fi

OUTDIR_BASE="$PROJ_DIR/bin/$CONFIG/$TFM"
OUTDIR_ABS=""
shopt -s nullglob
if [[ -n "$RID" ]]; then
  OUTDIR_ABS="$OUTDIR_BASE/$RID"
  [[ -d "$OUTDIR_ABS" ]] || die "no build directory: $OUTDIR_ABS (build with -r $RID?)"
else
  candidates=()
  if compgen -G "$OUTDIR_BASE/*.runtimeconfig.json" >/dev/null; then
    candidates+=("$OUTDIR_BASE")
  fi
  for rc in "$OUTDIR_BASE"/*/*.runtimeconfig.json; do
    candidates+=("$(dirname "$rc")")
  done
  if ((${#candidates[@]})); then
    OUTDIR_ABS="$(printf '%s\n' "${candidates[@]}" | sort -u | xargs -r -d '\n' ls -dt 2>/dev/null | head -1)"
  fi
  [[ -n "$OUTDIR_ABS" ]] || OUTDIR_ABS="$OUTDIR_BASE"
fi
shopt -u nullglob
[[ -d "$OUTDIR_ABS" ]] || die "no build directory here or in RID subdirectories: $OUTDIR_BASE"
MAIN_DLL_ABS=""
for rc in "$OUTDIR_ABS"/*.runtimeconfig.json; do
  [[ -e "$rc" ]] || continue
  cand="$OUTDIR_ABS/$(basename "$rc" .runtimeconfig.json).dll"
  if [[ -f "$cand" ]]; then MAIN_DLL_ABS="$cand"; break; fi
done
if [[ -z "$MAIN_DLL_ABS" ]]; then
  [[ -f "$OUTDIR_ABS/$PROJECT_NAME.dll" ]] || die "$PROJECT_NAME.dll not found in $OUTDIR_ABS"
  MAIN_DLL_ABS="$OUTDIR_ABS/$PROJECT_NAME.dll"
fi
[[ -f "$OUTDIR_ABS/$(basename "$MAIN_DLL_ABS" .dll).pdb" ]] \
  || warn "missing $(basename "$MAIN_DLL_ABS" .dll).pdb — without symbols breakpoints will not bind"

MAIN_DLL_REL="$(rel_from "$MAIN_DLL_ABS" "$START_DIR")"
note "outdir:    ${OUTDIR_ABS#"$PROJ_DIR"/}   (relative to project)"
note "dll:       $MAIN_DLL_REL   (relative to: $START_DIR)"

HELIX_DIR="$START_DIR/.helix"
LANG_TOML="$HELIX_DIR/languages.toml"
mkdir -p "$HELIX_DIR"

MAIN_DLL_REL="$MAIN_DLL_REL" RUN_ARGS="$RUN_ARGS" LANG_TOML="$LANG_TOML" \
HX_ENVS="$(IFS=$'\n'; printf '%s' "${ENVS[*]-}")" python3 - <<'PYEOF'
import json, os, re, shlex, sys

lang_toml = os.environ["LANG_TOML"]
program   = os.environ["MAIN_DLL_REL"]
run_args  = shlex.split(os.environ.get("RUN_ARGS", ""))

BEGIN = "# >>> hx-dotnet-debug (auto-generated) >>>"
END   = "# <<< hx-dotnet-debug <<<"

args_toml = "[" + ", ".join(json.dumps(a, ensure_ascii=False) for a in run_args) + "]"

envs = {}
for line in filter(None, os.environ.get("HX_ENVS", "").splitlines()):
    if "=" not in line:
        sys.stderr.write(f"warning: --env without '=': {line}\n")
        continue
    k, v = line.split("=", 1)
    envs[k.strip()] = v
env_toml = ""
if envs:
    env_toml = ", env = { " + ", ".join(f"{json.dumps(k)} = {json.dumps(v, ensure_ascii=False)}" for k, v in envs.items()) + " }"

snippet = f"""{BEGIN}
# Generated by hx-dotnet-debug. Re-running the script rewrites this section.
# NOTE: a custom [language.debugger] table FULLY replaces Helix's built-in
# netcoredbg config (transport/command/port-arg and the stock templates),
# so the whole block is repeated here.

[[language]]
name = "c-sharp"

[language.debugger]
name = "netcoredbg"
transport = "tcp"
command = "netcoredbg"
args = ["--interpreter=vscode"]
port-arg = "--server={{}}"

[[language.debugger.templates]]
name = "launch"
request = "launch"
args = {{ type = "coreclr", console = "internalConsole", internalConsoleOptions = "openOnSessionStart", program = {json.dumps(program, ensure_ascii=False)}, args = {args_toml}{env_toml} }}

[[language.debugger.templates]]
name = "attach"
request = "attach"
completion = ["pid"]
args = {{ processId = "{{0}}" }}
{END}
"""

old = ""
if os.path.exists(lang_toml):
    with open(lang_toml, encoding="utf-8") as f:
        old = f.read()

new = re.sub(re.escape(BEGIN) + r".*?" + re.escape(END) + r"\n?", "", old, flags=re.S).rstrip()
new = (new + "\n\n" if new else "") + snippet

try:
    import tomllib
    tomllib.loads(new)
except ModuleNotFoundError:
    pass  # python < 3.11
except Exception as e:
    sys.stderr.write(f"error: generated invalid TOML, file left unchanged: {e}\n")
    sys.exit(1)

with open(lang_toml, "w", encoding="utf-8") as f:
    f.write(new)
print(lang_toml)
PYEOF

note ""
note "done. In Helix:"
note "  1) open $START_DIR  (cd $START_DIR && hx)"
note "  2) Space G b — toggle a breakpoint, Space G l -> launch"
note "  3) program output shows in the status line and in :log-open"
