#!/usr/bin/env bash
# Fail-closed, honest local CI verification suite for niri-macos.
# Runs repo hygiene, shell syntax, Swift package structure, Markdown link,
# and fail-closed gitleaks checks everywhere; runs `swift build && swift test`
# on macOS (Darwin) and honestly skips Swift compilation on non-macOS hosts
# unless FLEET_CI_REQUIRE_SWIFT=1 / NIRI_REQUIRE_SWIFT=1 / --require-swift.
#
# Recommended invocation via fleet-ci:
#   FLEET_CI_STRICT=1 ~/Projects/fleet-ci/run-ci.sh --no-pull <repo>
set -euo pipefail

unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run the honest, fail-closed local CI suite for niri-macos:
  1. Standing-rules & public-exposure hygiene (zero symlinks, zero .hustlemc/.uncap,
     zero junk/.env files, zero AUR refs, zero hardcoded workstation paths,
     zero placeholder clone URL, zero gitleaks bypasses)
  2. Bash syntax checks on *.sh / bash-shebang scripts only (never Swift scripts)
  3. Swift package structure & internal Markdown link validation
  4. Swift build & test (runs on macOS; explicitly skipped on non-macOS hosts
     unless --require-swift / FLEET_CI_REQUIRE_SWIFT=1)
  5. Fail-closed gitleaks secret scan (full git history + staged superproject files)

Options:
  --strict         Enforce strict mode (default behavior; kept for fleet uniformity)
  --require-swift  Fail closed if macOS Swift build/test cannot run on this host
  -h, --help       Show this help and exit

Environment overrides (fleet-ci run-ci.sh preserves FLEET_CI_*):
  FLEET_CI_REPO_DIR              Override target repository root (non-symlink)
  FLEET_CI_STRICT=1              Equivalent to --strict
  FLEET_CI_REQUIRE_SWIFT=1       Fail closed if macOS Swift toolchain is unavailable
  NIRI_REQUIRE_SWIFT=1           Standalone alias for FLEET_CI_REQUIRE_SWIFT=1
  FLEET_CI_REQUIRE_SHELLCHECK=1  Fail closed if shellcheck is not installed
USAGE
}

die() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 1
}

die_usage() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 2
}

canon_dir() {
  local d="$1"
  while [[ "$d" != "/" && "$d" == */ ]]; do
    d="${d%/}"
  done
  [[ -n "$d" && ! -L "$d" && -d "$d" ]] || return 1
  (cd -P -- "$d" && pwd -P)
}

bootstrap_path() {
  local new_path="" entry
  local -a preferred=(
    "$HOME/.local/bin"
    "$HOME/.cargo/bin"
    "/opt/homebrew/bin"
  )
  for entry in "${preferred[@]}"; do
    if [[ -d "$entry" ]]; then
      case ":${new_path}:" in
        *":$entry:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry" ;;
      esac
    fi
  done
  local -a old_entries=()
  IFS=':' read -r -a old_entries <<< "${PATH:-}"
  for entry in "${old_entries[@]}"; do
    [[ -n "$entry" ]] || continue
    case ":${new_path}:" in
      *":$entry:"*) ;;
      *) new_path="${new_path:+$new_path:}$entry" ;;
    esac
  done
  export PATH="$new_path"
}

STRICT=0
REQ_SWIFT=0
REQ_SHELLCHECK=0
[[ "${FLEET_CI_STRICT:-0}" == "1" ]] && STRICT=1
if [[ "${FLEET_CI_REQUIRE_SWIFT:-0}" == "1" || "${NIRI_REQUIRE_SWIFT:-0}" == "1" ]]; then
  REQ_SWIFT=1
fi
[[ "${FLEET_CI_REQUIRE_SHELLCHECK:-0}" == "1" ]] && REQ_SHELLCHECK=1

while (( $# > 0 )); do
  case "$1" in
    --strict) STRICT=1; shift ;;
    --require-swift) REQ_SWIFT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1 (use --help for usage)" ;;
  esac
done

bootstrap_path

SCRIPT_SOURCE="${BASH_SOURCE[0]}"
[[ -f "$SCRIPT_SOURCE" && ! -L "$SCRIPT_SOURCE" ]] || die "Refusing missing or symlinked script: $SCRIPT_SOURCE"
SCRIPT_DIR="$(canon_dir "$(dirname -- "$SCRIPT_SOURCE")")" || die "Unable to resolve script directory"

if [[ -n "${FLEET_CI_REPO_DIR:-}" ]]; then
  REPO_DIR="$(canon_dir "$FLEET_CI_REPO_DIR")" || die "FLEET_CI_REPO_DIR must be an existing non-symlink directory: $FLEET_CI_REPO_DIR"
else
  REPO_DIR="$(canon_dir "$SCRIPT_DIR/..")" || die "Unable to resolve repository root"
fi

cd -- "$REPO_DIR"

for tool in bash git find grep python3 gitleaks; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: $tool"
done

git_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ -n "$git_top" ]] || die "Fail-closed: $REPO_DIR is not a git repository"
canon_top="$(canon_dir "$git_top")" || die "Unable to canonicalize git toplevel"
[[ "$canon_top" == "$REPO_DIR" ]] || die "Fail-closed: git toplevel '$canon_top' does not match REPO_DIR '$REPO_DIR'"

BASE_TMP=""
if [[ -n "${TMPDIR:-}" ]]; then
  cand_tmp="$TMPDIR"
  while [[ "$cand_tmp" != "/" && "$cand_tmp" == */ ]]; do cand_tmp="${cand_tmp%/}"; done
  if [[ -d "$cand_tmp" && ! -L "$cand_tmp" && -w "$cand_tmp" ]]; then
    BASE_TMP="$(canon_dir "$cand_tmp")"
  fi
fi
if [[ -z "$BASE_TMP" && -n "${HOME:-}" ]]; then
  cand_cache="$HOME/.cache/fleet-ci/work"
  if [[ -d "$cand_cache" && ! -L "$cand_cache" && -w "$cand_cache" ]]; then
    BASE_TMP="$(canon_dir "$cand_cache")"
  fi
fi
[[ -n "$BASE_TMP" ]] || BASE_TMP="/tmp"

CI_WORK=""
CLEANUP_DONE=0
cleanup() {
  local rc=$?
  if (( CLEANUP_DONE == 1 )); then return "$rc"; fi
  CLEANUP_DONE=1
  set +e
  [[ -n "${CI_WORK:-}" && -d "$CI_WORK" ]] && rm -rf -- "$CI_WORK"
  return "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

old_umask="$(umask)"
umask 077
CI_WORK="$(mktemp -d "$BASE_TMP/niri-macos-ci.XXXXXX")"
mkdir -p -m 700 -- "$CI_WORK/tmp" "$CI_WORK/wt-scan"
EMPTY_IGNORE="$CI_WORK/empty.gitleaksignore"
: > "$EMPTY_IGNORE"
umask "$old_umask"

export TMPDIR="$CI_WORK/tmp"
export TMP="$CI_WORK/tmp"
export TEMP="$CI_WORK/tmp"

stages_run=0
run_stage() {
  local label="$1"
  shift
  local start_s="$SECONDS"
  printf '\n=== [ci-local] %s ===\n' "$label"
  "$@"
  local elapsed=$((SECONDS - start_s))
  stages_run=$((stages_run + 1))
  printf -- '--- [ci-local] %s OK (%ds) ---\n' "$label" "$elapsed"
}

collect_repo_files() {
  local out_nul="$1"
  : > "$out_nul"
  git ls-files -z --cached --others --exclude-standard > "$out_nul"
}

stage_hygiene() {
  local links junk overrides meta
  links="$(find . \( -path './.git' -o -path './.build' -o -path './.swiftpm' \) -prune -o -type l -print)"
  [[ -z "$links" ]] || { printf 'Symlinks forbidden:\n%s\n' "$links" >&2; return 1; }

  junk="$(find . \( -path './.git' -o -path './.build' -o -path './.swiftpm' \) -prune -o \( \
    -name '.DS_Store' -o -name 'Thumbs.db' -o -name '*.swp' -o -name '*.bak' \
    -o -name '.env' -o -name '.env.*' -o -name '*.env' -o -name '*.env.*' \
  \) -print)"
  [[ -z "$junk" ]] || { printf 'Disallowed junk/env files found:\n%s\n' "$junk" >&2; return 1; }

  overrides="$(find . \( -path './.git' -o -path './.build' -o -path './.swiftpm' \) -prune -o \( \
    -name '.gitleaks.toml' -o -name '.gitleaksignore' -o -name 'gitleaks.toml' \
  \) -print)"
  [[ -z "$overrides" ]] || { printf 'Disallowed gitleaks override files:\n%s\n' "$overrides" >&2; return 1; }

  for meta in .hustlemc .uncap; do
    [[ ! -e "$meta" && ! -L "$meta" ]] || die "Internal metadata path must not exist in checkout: $meta"
    [[ -z "$(git ls-files -- "$meta")" ]] || die "Internal metadata path must not be tracked: $meta"
    git check-ignore -q -- "$meta/probe" || die "Internal metadata path must be ignored by .gitignore: $meta/"
  done

  local placeholder="your""username"
  if grep -qF -- "$placeholder" README.md; then
    die "README.md still contains placeholder clone owner"
  fi

  local files_nul="$CI_WORK/files.nul"
  collect_repo_files "$files_nul"

  local allow_needle="gitleaks"":allow"
  local aur_re='(^|[^[:alnum:]_])([y]ay|[p]aru|[m]akepkg|[P]KGBUILD|[a]ur\.archlinux\.org)([^[:alnum:]_]|$)'
  local path_re='([/]Users[/]|[/]home[/])[A-Za-z0-9._-]+'
  local rel bad=0

  while IFS= read -r -d '' rel; do
    [[ -f "$rel" && ! -L "$rel" ]] || continue
    if grep -qF -- "$allow_needle" "$rel"; then
      printf 'Disallowed inline gitleaks allow marker in: %s\n' "$rel" >&2
      bad=1
    fi
    if grep -Eq -- "$aur_re" "$rel"; then
      printf 'Disallowed AUR/packaging helper reference in: %s\n' "$rel" >&2
      bad=1
    fi
    if grep -Eq -- "$path_re" "$rel"; then
      printf 'Disallowed hardcoded workstation path in: %s\n' "$rel" >&2
      bad=1
    fi
  done < "$files_nul"

  (( bad == 0 )) || return 1
  printf 'Standing-rules & public-exposure hygiene clean (.hustlemc/.uncap absent & gitignored).\n'
}
run_stage "standing-rules & public-exposure hygiene" stage_hygiene

stage_bash_syntax() {
  local files_nul="$CI_WORK/files.nul"
  collect_repo_files "$files_nul"
  local -a sh_files=()
  local rel first
  while IFS= read -r -d '' rel; do
    [[ -f "$rel" && ! -L "$rel" ]] || continue
    if [[ "$rel" == *.sh ]]; then
      sh_files+=("$rel")
    else
      IFS= read -r first < "$rel" || first=""
      if [[ "$first" == '#!'*bash* || "$first" == '#!'*'/sh'* ]]; then
        sh_files+=("$rel")
      fi
    fi
  done < "$files_nul"

  (( ${#sh_files[@]} > 0 )) || die "No shell scripts found"
  local f
  for f in "${sh_files[@]}"; do
    printf 'bash -n -- %s\n' "$f"
    bash -n -- "$f"
  done

  if command -v shellcheck >/dev/null 2>&1; then
    printf 'shellcheck -- %s\n' "${sh_files[*]}"
    shellcheck -- "${sh_files[@]}"
  elif (( REQ_SHELLCHECK == 1 )); then
    die "shellcheck not installed (required by FLEET_CI_REQUIRE_SHELLCHECK=1)"
  else
    printf 'SKIP: shellcheck not installed (set FLEET_CI_REQUIRE_SHELLCHECK=1 to require)\n'
  fi
}
run_stage "bash syntax checks" stage_bash_syntax

stage_package_and_docs() {
  [[ -f Package.swift && ! -L Package.swift ]] || die "Package.swift missing or symlink"
  python3 -B - <<'PY'
import os, pathlib, re, subprocess, sys

repo = pathlib.Path.cwd().resolve()
pkg_text = (repo / "Package.swift").read_text(encoding="utf-8")

# Verify every target path declared in Package.swift exists and contains *.swift files
target_paths = re.findall(r'path:\s*"([^"]+)"', pkg_text)
if not target_paths:
    sys.stderr.write("No target paths found in Package.swift\n")
    sys.exit(1)

for tp in target_paths:
    d = (repo / tp).resolve()
    try:
        d.relative_to(repo)
    except ValueError:
        sys.stderr.write(f"Package.swift target path escapes repo: {tp}\n")
        sys.exit(1)
    if not d.is_dir():
        sys.stderr.write(f"Package.swift target directory missing: {tp}\n")
        sys.exit(1)
    swift_files = list(d.rglob("*.swift"))
    if not swift_files:
        sys.stderr.write(f"Package.swift target directory contains no *.swift files: {tp}\n")
        sys.exit(1)

# Verify explicit sources: [...] inside target blocks resolve
for block in re.finditer(r'path:\s*"([^"]+)"[^)]*?sources:\s*\[([^\]]+)\]', pkg_text, re.S):
    base = repo / block.group(1)
    for src in re.findall(r'"([^"]+)"', block.group(2)):
        if not (base / src).is_file():
            sys.stderr.write(f"Package.swift declared source missing: {block.group(1)}/{src}\n")
            sys.exit(1)

print(f"Verified {len(target_paths)} Package.swift target directories: {target_paths}")

# Internal Markdown link validation
raw = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"])
md_files = [
    os.fsdecode(item) for item in raw.split(b"\0")
    if item and os.fsdecode(item).endswith(".md") and os.path.isfile(os.fsdecode(item)) and not os.path.islink(os.fsdecode(item))
]
link_re = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
broken = []
checked = 0
for rel in sorted(md_files):
    text = pathlib.Path(rel).read_text(encoding="utf-8")
    in_fence = False
    for lineno, line in enumerate(text.splitlines(), 1):
        if re.match(r"^\s*```", line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        stripped = re.sub(r"`[^`]*`", "", line)
        for m in link_re.finditer(stripped):
            raw_target = m.group(1).strip()
            if raw_target.startswith("<") and raw_target.endswith(">"):
                raw_target = raw_target[1:-1].strip()
            target = raw_target.split()[0] if raw_target else ""
            if not target or target.startswith(("#", "http://", "https://", "mailto:")):
                continue
            target = target.split("#", 1)[0].split("?", 1)[0]
            if not target:
                continue
            checked += 1
            resolved = (repo / rel).parent.joinpath(target).resolve()
            try:
                resolved.relative_to(repo)
            except ValueError:
                broken.append(f"{rel}:{lineno}: escapes repo root -> {target}")
                continue
            if not resolved.exists():
                broken.append(f"{rel}:{lineno}: missing target -> {target}")

if broken:
    for b in broken:
        sys.stderr.write(f"BROKEN LINK: {b}\n")
    sys.exit(1)

print(f"Verified {checked} internal Markdown link(s) across {len(md_files)} file(s).")
PY
}
run_stage "Package.swift structure & Markdown links" stage_package_and_docs

stage_swift() {
  local host_os host_arch
  host_os="$(uname -s)"
  host_arch="$(uname -m)"
  if [[ "$host_os" == "Darwin" ]]; then
    command -v swift >/dev/null 2>&1 || die "swift toolchain not found on macOS host"
    printf 'swift build...\n'
    swift build
    printf 'swift test...\n'
    swift test
  else
    if (( REQ_SWIFT == 1 )); then
      die "Swift build/test requires macOS (AppKit/CoreGraphics/QuartzCore); current host is $host_os/$host_arch (FLEET_CI_REQUIRE_SWIFT=1)"
    fi
    printf 'SKIP: swift build/test skipped on non-macOS host (%s/%s) — Package.swift links macOS AppKit/CoreGraphics/QuartzCore (never fabricated; set FLEET_CI_REQUIRE_SWIFT=1 to fail closed)\n' \
      "$host_os" "$host_arch"
  fi
}
run_stage "Swift build & test (honest host check)" stage_swift

stage_gitleaks() {
  git rev-parse --verify HEAD >/dev/null 2>&1 || die "Fail-closed: HEAD commit missing"

  printf 'gitleaks git scan (full history, redacted, no allowlist)...\n'
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks git --redact --no-banner --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"

  local files_nul="$CI_WORK/files.nul"
  collect_repo_files "$files_nul"
  local copied=0 rel parent
  while IFS= read -r -d '' rel; do
    [[ -f "$rel" && ! -L "$rel" ]] || continue
    parent="$(dirname -- "$rel")"
    mkdir -p -- "$CI_WORK/wt-scan/$parent"
    cp -P -- "./$rel" "$CI_WORK/wt-scan/$rel"
    copied=$((copied + 1))
  done < "$files_nul"
  (( copied > 0 )) || die "No superproject files staged for gitleaks dir scan"

  printf 'gitleaks dir scan (%d superproject files, redacted, no allowlist)...\n' "$copied"
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks dir --redact --no-banner --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" \
    -- "$CI_WORK/wt-scan"
}
run_stage "fail-closed gitleaks secret scan" stage_gitleaks

printf '\n[ci-local] ALL STAGES PASSED (%d stages, strict=%d)\n' "$stages_run" "$STRICT"
