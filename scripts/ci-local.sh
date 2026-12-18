#!/usr/bin/env bash
# Fail-closed, offline, submodule-safe local CI verification suite for omnux.
# Never initializes or recurses into submodules.
#
# Recommended invocation via fleet-ci:
#   FLEET_CI_STRICT=1 ~/Projects/fleet-ci/run-ci.sh --no-pull <repo>
set -euo pipefail

unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML \
  MAKEFLAGS GNUMAKEFLAGS MFLAGS

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run the offline, submodule-safe, fail-closed local CI suite for omnux:
  1. Standing-rules & repo hygiene (superproject only; prunes submodules)
  2. Bash syntax checks on tracked superproject scripts (+ shellcheck when installed)
  3. Makefile dry-parse checks (make -n; never executes init or release)
  4. .gitmodules <-> 160000 gitlink integrity check (no embedded creds)
  5. Internal relative Markdown link validation
  6. Fail-closed gitleaks secret scan (git history + staged superproject files)

Options:
  --strict        Enforce strict mode (default behavior; kept for fleet uniformity)
  -h, --help      Show this help and exit

Environment overrides:
  FLEET_CI_REPO_DIR              Override target repository root (non-symlink)
  FLEET_CI_STRICT=1              Equivalent to --strict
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
REQ_SHELLCHECK=0
[[ "${FLEET_CI_STRICT:-0}" == "1" ]] && STRICT=1
[[ "${FLEET_CI_REQUIRE_SHELLCHECK:-0}" == "1" ]] && REQ_SHELLCHECK=1

while (( $# > 0 )); do
  case "$1" in
    --strict) STRICT=1; shift ;;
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

for tool in bash git find grep make python3 gitleaks; do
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
CI_WORK="$(mktemp -d "$BASE_TMP/omnux-ci.XXXXXX")"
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

# Discover 160000 submodule gitlink paths so find/gitleaks NEVER descend into submodule trees.
declare -a SUBMODULE_PATHS=()
while IFS= read -r sub_path; do
  [[ -n "$sub_path" ]] && SUBMODULE_PATHS+=("$sub_path")
done < <(git ls-files --stage | awk '$1 == "160000" { print $4 }' | sort -u)

declare -a FIND_PRUNE=(-path './.git')
for sp in "${SUBMODULE_PATHS[@]+"${SUBMODULE_PATHS[@]}"}"; do
  FIND_PRUNE+=(-o -path "./$sp")
done

collect_superproject_files() {
  local out_nul="$1"
  python3 -B - "$out_nul" <<'PY'
import os, subprocess, sys

out_path = sys.argv[1]
stage_out = subprocess.check_output(["git", "ls-files", "-z", "--stage"])
gitlinks = set()
for rec in stage_out.split(b"\0"):
    if not rec:
        continue
    meta, _, path = rec.partition(b"\t")
    if meta.startswith(b"160000 "):
        gitlinks.add(os.fsdecode(path))

raw = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"])
files = []
for item in raw.split(b"\0"):
    if not item:
        continue
    rel = os.fsdecode(item)
    if rel in gitlinks or any(rel.startswith(g + "/") for g in gitlinks):
        continue
    if os.path.isfile(rel) and not os.path.islink(rel):
        files.append(rel)

with open(out_path, "wb") as f:
    for p in sorted(set(files)):
        f.write(os.fsencode(p) + b"\0")
PY
}

stage_hygiene() {
  local links junk overrides
  links="$(find . \( "${FIND_PRUNE[@]}" \) -prune -o -type l -print)"
  [[ -z "$links" ]] || { printf 'Symlinks forbidden in superproject:\n%s\n' "$links" >&2; return 1; }

  junk="$(find . \( "${FIND_PRUNE[@]}" \) -prune -o \( \
    -name '.DS_Store' -o -name 'Thumbs.db' -o -name '*.swp' -o -name '*.bak' \
    -o -name '.env' -o -name '.env.*' -o -name '*.env' -o -name '*.env.*' \
  \) -print)"
  [[ -z "$junk" ]] || { printf 'Disallowed junk/env files found:\n%s\n' "$junk" >&2; return 1; }

  overrides="$(find . \( "${FIND_PRUNE[@]}" \) -prune -o \( \
    -name '.gitleaks.toml' -o -name '.gitleaksignore' -o -name 'gitleaks.toml' \
  \) -print)"
  [[ -z "$overrides" ]] || { printf 'Disallowed gitleaks override files:\n%s\n' "$overrides" >&2; return 1; }

  local files_nul="$CI_WORK/files.nul"
  collect_superproject_files "$files_nul"

  local allow_needle="gitleaks"":allow"
  local aur_cli_re='(^|[^[:alnum:]_])([y]ay|[p]aru|[m]akepkg|[a]ur\.archlinux\.org)([^[:alnum:]_]|$)'
  local pkgbuild_re='(^|[^[:alnum:]_])[P]KGBUILD([^[:alnum:]_]|$)'
  local path_re='([/]Users[/]|[/]home[/])[A-Za-z0-9._-]+'
  local rel bad=0

  while IFS= read -r -d '' rel; do
    [[ -f "$rel" && ! -L "$rel" ]] || continue
    if grep -qF -- "$allow_needle" "$rel"; then
      printf 'Disallowed inline gitleaks allow marker in: %s\n' "$rel" >&2
      bad=1
    fi
    if grep -Eq -- "$aur_cli_re" "$rel"; then
      printf 'Disallowed AUR CLI helper reference in: %s\n' "$rel" >&2
      bad=1
    fi
    if [[ "$rel" == "Makefile" || "$rel" == scripts/* || "$rel" == *.sh ]]; then
      if grep -Eq -- "$pkgbuild_re" "$rel"; then
        printf 'Disallowed packaging-helper reference in build/script file: %s\n' "$rel" >&2
        bad=1
      fi
    fi
    if grep -Eq -- "$path_re" "$rel"; then
      printf 'Disallowed hardcoded workstation path in: %s\n' "$rel" >&2
      bad=1
    fi
  done < "$files_nul"

  (( bad == 0 )) || return 1
  printf 'Standing-rules hygiene clean across superproject (submodules pruned: %s).\n' "${SUBMODULE_PATHS[*]:-none}"
}
run_stage "standing-rules & hygiene" stage_hygiene

stage_bash_syntax() {
  local files_nul="$CI_WORK/files.nul"
  collect_superproject_files "$files_nul"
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

stage_makefile() {
  [[ -f Makefile && ! -L Makefile ]] || die "Makefile missing or symlink"
  local t
  for t in target help build-m1n1 build-installer release; do
    printf 'make -n %s\n' "$t"
    make -n "$t" >/dev/null
  done
  printf 'Makefile dry-parse verified across 5 targets (zero submodule mutation).\n'
}
run_stage "Makefile offline dry-parse check" stage_makefile

stage_gitmodules() {
  [[ -f .gitmodules && ! -L .gitmodules ]] || die ".gitmodules missing or symlink"
  python3 -B - <<'PY'
import os, re, subprocess, sys

cfg_lines = subprocess.check_output(
    ["git", "config", "--file", ".gitmodules", "--list"], text=True
).splitlines()

by_name = {}
for line in cfg_lines:
    key, _, val = line.partition("=")
    m = re.match(r"^submodule\.([^.]+)\.(.+)$", key)
    if not m:
        continue
    name, field = m.group(1), m.group(2)
    by_name.setdefault(name, {})[field] = val

if not by_name:
    sys.stderr.write("No submodules declared in .gitmodules\n")
    sys.exit(1)

declared_paths = set()
for name, fields in sorted(by_name.items()):
    path = fields.get("path", "").strip()
    url = fields.get("url", "").strip()
    if not path or not url:
        sys.stderr.write(f"Submodule {name!r} missing path or url\n")
        sys.exit(1)
    if not url.startswith("https://"):
        sys.stderr.write(f"Submodule {name!r} url must be https:// (got {url!r})\n")
        sys.exit(1)
    if re.match(r"^https://[^/]*@", url):
        sys.stderr.write(f"Submodule {name!r} url contains embedded credentials\n")
        sys.exit(1)
    declared_paths.add(path)

stage_out = subprocess.check_output(["git", "ls-files", "-z", "--stage"])
gitlink_paths = set()
for rec in stage_out.split(b"\0"):
    if not rec:
        continue
    meta, _, path = rec.partition(b"\t")
    if meta.startswith(b"160000 "):
        gitlink_paths.add(os.fsdecode(path))

if declared_paths != gitlink_paths:
    sys.stderr.write(
        f".gitmodules paths {sorted(declared_paths)} != 160000 gitlinks {sorted(gitlink_paths)}\n"
    )
    sys.exit(1)

print(f"Verified {len(declared_paths)} submodule entries match 160000 gitlinks cleanly: {sorted(declared_paths)}")
PY
}
run_stage ".gitmodules & gitlink integrity" stage_gitmodules

stage_markdown_links() {
  python3 -B - <<'PY'
import os, pathlib, re, subprocess, sys

repo = pathlib.Path.cwd().resolve()
stage_out = subprocess.check_output(["git", "ls-files", "-z", "--stage"])
gitlinks = set()
for rec in stage_out.split(b"\0"):
    if not rec:
        continue
    meta, _, path = rec.partition(b"\t")
    if meta.startswith(b"160000 "):
        gitlinks.add(os.fsdecode(path))

raw = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"])
md_files = []
for item in raw.split(b"\0"):
    if not item:
        continue
    rel = os.fsdecode(item)
    if rel in gitlinks or any(rel.startswith(g + "/") for g in gitlinks):
        continue
    if rel.endswith(".md") and os.path.isfile(rel) and not os.path.islink(rel):
        md_files.append(rel)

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
run_stage "internal Markdown link check" stage_markdown_links

stage_gitleaks() {
  git rev-parse --verify HEAD >/dev/null 2>&1 || die "Fail-closed: HEAD commit missing"

  printf 'gitleaks git scan (superproject history, redacted, no allowlist)...\n'
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks git --redact --no-banner --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"

  local files_nul="$CI_WORK/files.nul"
  collect_superproject_files "$files_nul"
  local copied=0 rel parent
  while IFS= read -r -d '' rel; do
    [[ -f "$rel" && ! -L "$rel" ]] || continue
    parent="$(dirname -- "$rel")"
    mkdir -p -- "$CI_WORK/wt-scan/$parent"
    cp -P -- "./$rel" "$CI_WORK/wt-scan/$rel"
    copied=$((copied + 1))
  done < "$files_nul"
  (( copied > 0 )) || die "No superproject files staged for gitleaks dir scan"

  printf 'gitleaks dir scan (%d superproject files, submodules excluded, redacted)...\n' "$copied"
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks dir --redact --no-banner --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" \
    -- "$CI_WORK/wt-scan"
}
run_stage "fail-closed gitleaks secret scan" stage_gitleaks

printf '\n[ci-local] ALL STAGES PASSED (%d stages, strict=%d)\n' "$stages_run" "$STRICT"
