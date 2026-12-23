#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Usage: ./install.sh [--source URL|DIR] [--link] [--with-skill]' \
    '                    [--prefix DIR] [--force] [--dry-run]' \
    '  --source     Tern plugin source (default: directory of this script)' \
    '  --link       Use a local checkout in place with tern plugin link' \
    '  --with-skill Link SKILL.md under ~/.agents/skills/tern-delegate' \
    '  --prefix     CLI directory (default: ~/.local/bin)' \
    '  --force      Replace a copied plugin and conflicting CLI or skill files' \
    '  --dry-run    Print the plan without installing or changing files'
}

fail() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

source_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
prefix=$HOME/.local/bin
link=false
skill=false
force=false
dry=false
while (($#)); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --link) link=true ;;
    --with-skill) skill=true ;;
    --force) force=true ;;
    --dry-run) dry=true ;;
    --source|--prefix)
      [[ -n ${2:-} && $2 != -* ]] || fail "Expected a value after $1"
      if [[ $1 == --source ]]; then source_dir=$2; else prefix=$2; fi
      shift ;;
    *) fail "Unknown option: $1 (try --help)" ;;
  esac
  shift
done

command -v tern >/dev/null || fail 'Tern CLI is required on PATH'
command -v python3 >/dev/null || fail 'Python 3.10+ is required on PATH'
python3 -B -c 'import sys; sys.exit(sys.version_info < (3, 10))' || fail 'Python 3.10+ required'

if [[ -d $source_dir ]]; then
  source_dir=$(cd -P -- "$source_dir" && pwd)
  [[ -f $source_dir/plugin.toml && -f $source_dir/bin/tern-delegate && -x $source_dir/bin/tern-delegate ]] ||
    fail "Incomplete plugin directory: $source_dir"
  grep -Eq '^[[:space:]]*id[[:space:]]*=[[:space:]]*"tern-delegate"[[:space:]]*(#.*)?$' "$source_dir/plugin.toml" ||
    fail "Expected a tern-delegate manifest in $source_dir"
  if $skill && [[ ! -f $source_dir/skill/SKILL.md ]]; then
    fail "Missing skill in $source_dir"
  fi
else
  $link && fail '--link requires a local directory'
  case $source_dir in
    github.com/*/*|https://*|http://*|git@*|ssh://*) ;;
    *) fail "Expected a directory or Git URL: $source_dir" ;;
  esac
fi

plugins=$(tern plugin dir)
[[ $plugins == /* ]] || fail 'Expected an absolute path from tern plugin dir'
marker=$plugins/tern-delegate.path
plugin=$plugins/tern-delegate
cmd=(tern plugin install "$source_dir")
if $link; then
  cmd=(tern plugin link "$source_dir")
  plugin=$source_dir
elif $force; then
  cmd+=(--force)
fi

check_target() {
  local dest=$1 target=$2
  if [[ -L $dest && $(readlink "$dest") == "$target" ]]; then return; fi
  if [[ -e $dest || -L $dest ]]; then
    if [[ ! -L $dest && ! -f $dest ]]; then
      fail "Refusing to replace a directory or special file: $dest"
    elif ! $force; then
      if $dry; then
        printf 'Conflict: %s (would need --force)\n' "$dest" >&2
      else
        fail "Already exists: $dest. Back it up or use --force."
      fi
    fi
  fi
}

cli=$prefix/tern-delegate
skill_file=$HOME/.agents/skills/tern-delegate/SKILL.md
check_target "$cli" "$plugin/bin/tern-delegate"
if $skill; then check_target "$skill_file" "$plugin/skill/SKILL.md"; fi
if $dry; then printf 'Would run'; else printf 'Running'; fi
printf ' %q' "${cmd[@]}"
printf '\n'
if ! $dry; then
  "${cmd[@]}"
  if [[ -L $marker ]]; then
    fail "Refusing a symlink as a Tern path file: $marker"
  elif [[ -f $marker ]]; then
    plugin=$(cat "$marker")
    [[ $plugin == /* ]] || fail "Invalid link path in $marker"
    if $link && [[ ! $plugin -ef $source_dir ]]; then
      fail "Tern linked a different directory: $plugin"
    fi
  elif $link; then
    fail "Missing Tern link file: $marker"
  fi
  [[ -f $plugin/plugin.toml && -f $plugin/bin/tern-delegate && -x $plugin/bin/tern-delegate ]] ||
    fail "Missing plugin or executable CLI in $plugin"
  if $skill; then
    [[ -f $plugin/skill/SKILL.md ]] || fail "Missing skill in $plugin"
  fi
fi

link_file() {
  local dest=$1 target=$2
  printf 'Link %s -> %s\n' "$dest" "$target"
  if $dry; then return; fi
  if [[ -L $dest && $(readlink "$dest") == "$target" ]]; then return; fi
  mkdir -p -- "${dest%/*}"
  python3 -B -c '
import os, sys, tempfile
dest, target, force = sys.argv[1:]
if (os.path.samefile(os.path.dirname(dest), os.path.dirname(target))
        and os.path.basename(dest) == os.path.basename(target)):
    sys.exit("Destination would overwrite the plugin source: " + dest)
if force == "true":
    with tempfile.TemporaryDirectory(dir=os.path.dirname(dest)) as tmp:
        link = os.path.join(tmp, "new")
        os.symlink(target, link)
        os.replace(link, dest)
else:
    os.symlink(target, dest)
' "$dest" "$target" "$force"
}

link_file "$cli" "$plugin/bin/tern-delegate"
if $skill; then link_file "$skill_file" "$plugin/skill/SKILL.md"; fi

config=$HOME/.config/tern-delegate
if [[ -z ${TERN_DELEGATE_CONFIG+x} && ! -e $config/config.toml && ! -L $config/config.toml &&
      ! -e $config/config.json && ! -L $config/config.json ]]; then
  printf 'Optional: copy %s to %s\n' "$plugin/examples/config.minimal.toml" "$config/config.toml"
fi
printf 'Add %s to PATH and run tern-delegate roles in Tern.\n' "$prefix"
