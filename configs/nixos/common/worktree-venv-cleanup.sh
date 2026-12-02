#!/usr/bin/env bash

root=$HOME/repos/worktrees
[[ ! -L $root && -d $root ]] || exit 0
cd -P -- "$root"
root=$PWD
PATH=$PATH:/usr/sbin
export LC_ALL=C.UTF-8
shopt -s dotglob nullglob

# Skip mounted worktrees and nested mounts, including same-device bind mounts.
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

candidates=()
for worktree in "$root"/*; do
  [[ ! -L $worktree && -d $worktree ]] || continue
  # lsof escapes backslashes and non-printable characters in paths.
  [[ $worktree != *\\* && $worktree != *[![:print:]]* ]] || continue
  [[ -f $worktree/.git || -d $worktree/.git ]] || continue
  venv="$worktree/.venv"
  [[ ! -L $venv && -d $venv ]] || continue
  for target in "${mounts[@]}"; do
    [[ $target != "$worktree" && $target != "$worktree/"* ]] || continue 2
  done
  candidates+=("$worktree")
done
(( ${#candidates[@]} )) || exit 0

# One snapshot before the age scans. A failed snapshot aborts before any removal.
busy_names=$(lsof -n -P -w -Fn | ROOT="$root" awk '
  BEGIN { prefix = "n" ENVIRON["ROOT"] "/" }
  index($0, prefix) == 1 {
    name = substr($0, length(prefix) + 1)
    sub(/\/.*/, "", name)
    if (name != "" && !seen[name]++) print name
  }')
declare -A busy=()
while IFS= read -r name; do
  [[ -z $name ]] || busy["$name"]=1
done <<< "$busy_names"

failed=0
for worktree in "${candidates[@]}"; do
  [[ ! ${busy[${worktree##*/}]+in_use} && ! -L $worktree ]] || continue
  venv="$worktree/.venv"
  [[ ! -L $venv && -d $venv ]] || continue
  # GNU find uses a rolling 24-hour window. Preserved mtimes don't hide new ctimes.
  changed=$(find "$worktree" -ctime -1 -print -quit 2>/dev/null) || continue
  [[ -z $changed ]] || continue
  # Files may be hard-linked to the uv cache. Only chmod directories.
  if find "$venv" -xdev -type d ! -perm -u=w -exec chmod u+w -- {} + \
      && rm -rf --one-file-system -- "$venv"; then
    printf 'Removed %q\n' "$venv"
  else
    failed=1
  fi
done
exit "$failed"
