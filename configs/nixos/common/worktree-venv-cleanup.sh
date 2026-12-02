#!/usr/bin/env bash

root=$HOME/repos/worktrees
[[ ! -L $root && -d $root ]] || exit 0
cd -P -- "$root"
root=$PWD
export LC_ALL=C.UTF-8
shopt -s dotglob nullglob

candidates=()
for worktree in "$root"/*; do
  [[ ! -L $worktree && -d $worktree ]] || continue
  # lsof escapes backslashes and non-printable characters in paths.
  [[ $worktree != *\\* && $worktree != *[![:print:]]* ]] || continue
  [[ -f $worktree/.git || -d $worktree/.git ]] || continue
  venv="$worktree/.venv"
  [[ ! -L $venv && -d $venv ]] && candidates+=("$worktree")
done
(( ${#candidates[@]} )) || exit 0

# Skip nested mounts, including same-device bind mounts that -xdev cannot see.
mounts=()
if [[ $OSTYPE == darwin* ]]; then
  mount_table=$(/sbin/mount)
  while IFS= read -r line; do
    target=${line#* on }
    mounts+=("${target% (*}")
  done <<< "$mount_table"
else
  while read -r _ _ _ _ target _; do
    printf -v target '%b' "$target"
    mounts+=("$target")
  done < /proc/self/mountinfo
fi

# One snapshot for cwd, open fds and mappings. A failed snapshot aborts the run.
used=$(lsof -n -P -w -Fn | ROOT="$root" awk 'index($0, "n" ENVIRON["ROOT"] "/") == 1')
declare -A busy=()
while IFS= read -r path; do
  path=${path#"n$root/"}
  [[ -z $path ]] || busy["${path%%/*}"]=1
done <<< "$used"

failed=0
for worktree in "${candidates[@]}"; do
  [[ ! ${busy[${worktree##*/}]+in_use} && ! -L $worktree ]] || continue
  for target in "${mounts[@]}"; do
    [[ $target != "$worktree/"* ]] || continue 2
  done
  # GNU find uses a rolling 24-hour window. Preserved mtimes don't hide new ctimes.
  changed=$(find "$worktree" -ctime -1 -print -quit) || { failed=1; continue; }
  [[ -z $changed ]] || continue
  venv="$worktree/.venv"
  [[ ! -L $venv && -d $venv ]] || continue
  # Files may be hard-linked to the uv cache. Only chmod directories.
  if find "$venv" -xdev -type d ! -perm -u=w -exec chmod -h u+w -- {} + \
      && rm -rf --one-file-system -- "$venv"; then
    printf 'Removed %q\n' "$venv"
  else
    failed=1
  fi
done
exit "$failed"
