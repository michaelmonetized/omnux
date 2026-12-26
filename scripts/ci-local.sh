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

# Collect superproject file list and 160000 submodule gitlink paths once.
SUPERPROJECT_FILES_NUL="$CI_WORK/files.nul"
SUBMODULE_PATHS_FILE="$CI_WORK/submodules.txt"
python3 -B - "$SUPERPROJECT_FILES_NUL" "$SUBMODULE_PATHS_FILE" <<'PY'
import os, subprocess, sys

files_out, subs_out = sys.argv[1], sys.argv[2]
stage_out = subprocess.check_output(["git", "ls-files", "-z", "--stage"])
gitlinks = set()
for rec in stage_out.split(b"\0"):
    if not rec:
        continue
    meta, _, path = rec.partition(b"\t")
    if meta.startswith(b"160000 "):
        gitlinks.add(os.fsdecode(path))

with open(subs_out, "w", encoding="utf-8") as f:
    for p in sorted(gitlinks):
        f.write(p + "\n")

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

with open(files_out, "wb") as f:
    for p in sorted(set(files)):
        f.write(os.fsencode(p) + b"\0")
PY

declare -a SUBMODULE_PATHS=()
while IFS= read -r sub_path; do
  [[ -n "$sub_path" ]] && SUBMODULE_PATHS+=("$sub_path")
done < "$SUBMODULE_PATHS_FILE"

stage_hygiene() {
  python3 -B - "$SUPERPROJECT_FILES_NUL" "$SUBMODULE_PATHS_FILE" <<'PY'
import fnmatch, os, re, sys

files_nul, subs_file = sys.argv[1], sys.argv[2]
with open(subs_file, encoding="utf-8") as f:
    submodules = {line.strip() for line in f if line.strip()}

prune_top = {".git"} | submodules
links, junk, overrides = [], [], []
junk_pats = (".DS_Store", "Thumbs.db", "*.swp", "*.bak", ".env", ".env.*", "*.env", "*.env.*")
override_names = {".gitleaks.toml", ".gitleaksignore", "gitleaks.toml"}

for root, dirs, files in os.walk(".", followlinks=False):
    rel_root = "" if root == "." else root[2:]
    kept = []
    for d in dirs:
        rel_d = f"{rel_root}/{d}" if rel_root else d
        full_d = os.path.join(root, d)
        if os.path.islink(full_d):
            if rel_d not in prune_top:
                links.append("./" + rel_d)
            continue
        if rel_d in prune_top:
            continue
        kept.append(d)
    dirs[:] = kept

    for name in files:
        rel_f = f"{rel_root}/{name}" if rel_root else name
        full_f = os.path.join(root, name)
        if os.path.islink(full_f):
            links.append("./" + rel_f)
        if any(fnmatch.fnmatchcase(name, pat) for pat in junk_pats):
            junk.append("./" + rel_f)
        if name in override_names:
            overrides.append("./" + rel_f)

if links:
    sys.stderr.write("Symlinks forbidden in superproject:\n" + "\n".join(sorted(links)) + "\n")
    sys.exit(1)
if junk:
    sys.stderr.write("Disallowed junk/env files found:\n" + "\n".join(sorted(junk)) + "\n")
    sys.exit(1)
if overrides:
    sys.stderr.write("Disallowed gitleaks override files:\n" + "\n".join(sorted(overrides)) + "\n")
    sys.exit(1)

allow_needle = "gitleaks" + ":allow"
aur_cli_re = re.compile(r"(^|[^A-Za-z0-9_])([y]ay|[p]aru|[m]akepkg|[a]ur\.archlinux\.org)([^A-Za-z0-9_]|$)")
pkgbuild_re = re.compile(r"(^|[^A-Za-z0-9_])[P]KGBUILD([^A-Za-z0-9_]|$)")
path_re = re.compile(r"([/]Users[/]|[/]home[/])[A-Za-z0-9._-]+")

with open(files_nul, "rb") as f:
    rel_files = [os.fsdecode(p) for p in f.read().split(b"\0") if p]

bad = 0
for rel in rel_files:
    if not os.path.isfile(rel) or os.path.islink(rel):
        continue
    with open(rel, "r", encoding="utf-8", errors="ignore") as fh:
        text = fh.read()
    if allow_needle in text:
        sys.stderr.write(f"Disallowed inline gitleaks allow marker in: {rel}\n")
        bad = 1
    if aur_cli_re.search(text):
        sys.stderr.write(f"Disallowed AUR CLI helper reference in: {rel}\n")
        bad = 1
    if rel == "Makefile" or rel.startswith("scripts/") or rel.endswith(".sh"):
        if pkgbuild_re.search(text):
            sys.stderr.write(f"Disallowed packaging-helper reference in build/script file: {rel}\n")
            bad = 1
    if path_re.search(text):
        sys.stderr.write(f"Disallowed hardcoded workstation path in: {rel}\n")
        bad = 1

if bad:
    sys.exit(1)
PY
  printf 'Standing-rules hygiene clean across superproject (submodules pruned: %s).\n' "${SUBMODULE_PATHS[*]:-none}"
}
run_stage "standing-rules & hygiene" stage_hygiene

stage_bash_syntax() {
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
  done < "$SUPERPROJECT_FILES_NUL"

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
  printf 'make -n target help build-m1n1 build-installer release\n'
  make -n target help build-m1n1 build-installer release >/dev/null
  printf 'Makefile dry-parse verified across 5 targets (zero submodule mutation).\n'
}
run_stage "Makefile offline dry-parse check" stage_makefile

stage_gitmodules() {
  [[ -f .gitmodules && ! -L .gitmodules ]] || die ".gitmodules missing or symlink"
  python3 -B - "$SUBMODULE_PATHS_FILE" <<'PY'
import re, subprocess, sys

with open(sys.argv[1], encoding="utf-8") as f:
    gitlink_paths = {line.strip() for line in f if line.strip()}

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
  python3 -B - "$SUPERPROJECT_FILES_NUL" <<'PY'
import os, pathlib, re, sys

repo = pathlib.Path.cwd().resolve()
with open(sys.argv[1], "rb") as f:
    md_files = [
        os.fsdecode(p) for p in f.read().split(b"\0")
        if p and os.fsdecode(p).endswith(".md")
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
run_stage "internal Markdown link check" stage_markdown_links

stage_gitleaks() {
  git rev-parse --verify HEAD >/dev/null 2>&1 || die "Fail-closed: HEAD commit missing"

  printf 'gitleaks git scan (superproject history, redacted, no allowlist)...\n'
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks git --redact --no-banner --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"

  local copied
  copied="$(python3 -B - "$SUPERPROJECT_FILES_NUL" "$CI_WORK/wt-scan" <<'PY'
import os, shutil, sys

files_nul, dst_root = sys.argv[1], sys.argv[2]
with open(files_nul, "rb") as f:
    rel_files = [os.fsdecode(p) for p in f.read().split(b"\0") if p]

copied = 0
for rel in rel_files:
    if not os.path.isfile(rel) or os.path.islink(rel):
        continue
    dst = os.path.join(dst_root, rel)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(rel, dst)
    copied += 1
print(copied)
PY
)"
  (( copied > 0 )) || die "No superproject files staged for gitleaks dir scan"

  printf 'gitleaks dir scan (%d superproject files, submodules excluded, redacted)...\n' "$copied"
  env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
    gitleaks dir --redact --no-banner --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" \
    -- "$CI_WORK/wt-scan"
}
run_stage "fail-closed gitleaks secret scan" stage_gitleaks

printf '\n[ci-local] ALL STAGES PASSED (%d stages, strict=%d)\n' "$stages_run" "$STRICT"
