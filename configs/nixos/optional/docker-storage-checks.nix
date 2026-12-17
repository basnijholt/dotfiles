# Shared mount and metadata invariants for the live store and the B2 mirror.
''
  storage_error() {
    printf 'Docker storage: %s\n' "$*" >&2
    exit 1
  }

  check_mount() {
    local path="$1" expected_source="$2" expected_type="$3" access="$4"
    local row source type vfs fs device_id mount_id fd field value effective_id=""
    [[ ! -L "$path" ]] || storage_error "$path is a symlink"
    row=$(findmnt --nofsroot --nocanonicalize -rn -M "$path" -o SOURCE,FSTYPE,VFS-OPTIONS,FS-OPTIONS,MAJ:MIN,ID) &&
      [[ "$row" != *$'\n'* ]] || storage_error "$path is not a single exact mountpoint"
    read -r source type vfs fs device_id mount_id <<< "$row"
    [[ -n "$mount_id" ]] || storage_error "could not identify the mount at $path"

    # An exact mountinfo entry can be hidden by a later mount over an ancestor.
    # Compare it with the mount reached by opening the path in this namespace.
    exec {fd}< "$path" || storage_error "cannot open $path"
    while read -r field value; do
      if [[ "$field" = mnt_id: ]]; then
        effective_id=$value
        break
      fi
    done < "/proc/self/fdinfo/$fd"
    exec {fd}<&-
    [[ "$mount_id" = "$effective_id" ]] || storage_error "$path is not the visible mount"

    case "$access" in
      rw) [[ ,$vfs, = *,rw,* && ,$fs, = *,rw,* && ,$vfs,$fs, != *,ro,* ]] ;;
      ro) [[ ,$vfs,$fs, = *,ro,* ]] ;;
      *) storage_error "invalid mount access check: $access" ;;
    esac || storage_error "$path must be $access"
    if [[ -n "$expected_source" ]]; then
      # findmnt --raw hex-escapes whitespace and other unsafe bytes.
      printf -v source '%b' "$source"
      case "$expected_source" in
        UUID=*|LABEL=*|PARTUUID=*|PARTLABEL=*)
          expected_source=$(findfs "$expected_source") || storage_error "cannot resolve $2" ;;
      esac
      if [[ "$source" = /* ]]; then
        source=$(realpath -e -- "$source") || storage_error "cannot resolve the source of $path"
      fi
      if [[ "$expected_source" = /* ]]; then
        expected_source=$(realpath -e -- "$expected_source") || storage_error "cannot resolve $2"
      fi
      [[ "$source" = "$expected_source" ]] || storage_error "$path: expected $2, got $source"
    fi
    [[ -z "$expected_type" || "$type" = "$expected_type" ]] ||
      storage_error "$path: expected $expected_type, got $type"
    printf '%s\n' "$device_id"
  }

  check_metadata() {
    local db="$1/metadata.db"
    [[ ! -L "$db" && -f "$db" && -s "$db" ]] ||
      storage_error "$db must be a non-empty regular file (not a symlink)"
  }
''
