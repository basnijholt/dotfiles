# Run only as a llama-swap backend; v282 starts it in its own process group.
runtime=/run/llama-swap-vllm/glimmer-turbo
socket_dir=$runtime/socket
socket=$socket_dir/server.sock
container=llama-swap-glimmer-turbo
owner=io.github.basnijholt.llama-swap=glimmer-turbo
image=sha256:2ac8c63d7e70f8dd60d3fb17af660ac747f23d3c6a24e900811a721b76ba9450
models=/home/basnijholt/.local/share/glimmer-turbo/models
docker=(docker --config "$runtime" --host unix:///run/docker.sock)
request=(timeout -k 0.2s 1s "${docker[@]}")

port=${1:-}
[[ $port == cleanup || $port =~ ^[0-9]{1,5}$ ]] || exit 2
umask 077
mkdir -p -- "$socket_dir"
# HUP can publish a replacement before the old launcher exits.
exec 9>"$runtime/lock"
flock 9

remove_container() {
    local id=${1:-} remaining
    # Resolve the immutable ID under the lock, never remove by a reusable name.
    if [[ -z $id ]]; then
        id=$(exec "${request[@]}" container ls -aq --no-trunc \
            --filter "name=^/$container$" --filter "label=$owner" 9>&-) || return 1
    fi
    if [[ -n $id ]] && ! "${request[@]}" container rm --force "$id" 9>&- >/dev/null; then
        remaining=$(exec "${request[@]}" container ls -aq --filter "id=$id" 9>&-) || return 1
        [[ -z $remaining ]] || return 1
    fi
    [[ ! -S $socket ]] || unlink -- "$socket" 9>&-
}

remove_container
[[ $port != cleanup ]] || exit 0

# Invoked by the EXIT trap.
# shellcheck disable=SC2329
finish() {
    local status=$? pid
    trap '' TERM INT
    # Stop the relay (including forked connections) even if only Docker died.
    kill -TERM -- "-$$" 2>/dev/null || true
    if ! remove_container "$container_id"; then
        echo "Glimmer Turbo: Docker cleanup did not complete for $container" >&2
        status=1
    fi
    for pid in $(jobs -pr 9>&-); do
        kill -KILL "$pid" 2>/dev/null || true
    done
    wait
    exit "$status"
}
container_id=
trap 'finish' EXIT
trap 'exit 0' TERM INT

# Create before attaching so an aborted launch cannot start an unknown container.
# Explicit ID cleanup owns removal so Docker auto-removal cannot race cancellation.
container_id=$(exec "${request[@]}" create --name "$container" --label "$owner" \
    --pull=never --init --device nvidia.com/gpu=0 \
    --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp:size=64m \
    --mount "type=bind,src=$models,dst=/models,readonly" \
    --mount "type=bind,src=$socket_dir,dst=/run/glimmer-turbo" \
    --env SPEC_TREE_N=32 --env SPEC_TREE_GROW=0.01,0.5,0.8 --env LLAMA_ARG_BATCH=1536 \
    "$image" --offline --no-ui --no-mmproj \
    -m /models/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf -ngl 999 -fa on -np 1 -c 262144 -ctk q8_0 -ctv q8_0 \
    --model-draft /models/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf -ngld 999 --spec-type draft-dflash --spec-draft-n-max 15 \
    --jinja --temp 1.0 --top-p 0.95 --top-k 64 --alias muse-glimmer:1.5-30b-turbo \
    --host /run/glimmer-turbo/server.sock 9>&-)

# Launch and wait in one compound command so an early exit is visible to wait -n.
{
    "${docker[@]}" start --attach "$container_id" 9>&- &
    socat "TCP4-LISTEN:$port,bind=127.0.0.1,reuseaddr,fork" "UNIX-CONNECT:$socket" 9>&- &
    wait -n
}
