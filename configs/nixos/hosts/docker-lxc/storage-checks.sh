# Sourced by Docker and the B2 backup service.
storage_error() {
    echo "$*" >&2
    exit 1
}

require_zfs_mount() {
    local path=$1 dataset=$2 mode=$3
    local id source type vfs fs visible_id
    read -r id source type vfs fs < <(
        findmnt --nocanonicalize -rn -M "$path" -o ID,SOURCE,FSTYPE,VFS-OPTIONS,FS-OPTIONS
    ) || storage_error "Missing ZFS mount $dataset at $path"

    [[ -d $path && ! -L $path && $type == zfs && $source == "$dataset" ]] ||
        storage_error "Expected ZFS mount $dataset at $path"

    # A parent mount can hide a disk that still appears in mountinfo.
    visible_id=$(awk '$1 == "mnt_id:" { print $2 }' /proc/self/fdinfo/3 3<"$path")
    [[ -n $id && $id == "$visible_id" ]] || storage_error "Hidden ZFS mount $dataset at $path"

    # A read-only mount or filesystem prevents writes. Both must allow writes for Docker.
    case $mode in
        rw) [[ ,$vfs, == *,rw,* && ,$fs, == *,rw,* ]] ||
                storage_error "Expected writable ZFS mount $dataset" ;;
        ro) [[ ,$vfs,$fs, == *,ro,* ]] ||
                storage_error "Expected read-only ZFS mount $dataset" ;;
        *) storage_error "Unknown mount mode $mode" ;;
    esac
}

require_docker_metadata() {
    local db=$1/metadata.db
    [[ ! -L $db && -f $db && -s $db ]] || storage_error "Missing Docker volume metadata: $db"
}
