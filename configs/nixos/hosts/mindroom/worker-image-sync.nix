{ pkgs, ... }:
let
  stateDir = "/var/lib/mindroom-worker-image-sync";
  slice = "mindroom-docker-build";
  syncUnit = "mindroom-worker-image-sync.service";
  tools = with pkgs; [ coreutils docker gawk git jq util-linux ];
  common = ''
    shopt -s -o errexit nounset pipefail
    export LC_ALL=C GIT_NO_LAZY_FETCH=1
    if [[ -n ''${INVOCATION_ID:-} || ''${1:-} == --systemd ]]; then
      unset MINDROOM_SYNC_STATE_DIR MINDROOM_SYNC_REPO MINDROOM_SYNC_DOCS_DIR MINDROOM_SYNC_BASE_IMAGE MINDROOM_SYNC_REGISTRY
    fi
    state="''${MINDROOM_SYNC_STATE_DIR:-${stateDir}}"
    repo="''${MINDROOM_SYNC_REPO:-/srv/mindroom}"
    docs="''${MINDROOM_SYNC_DOCS_DIR:-/home/basnijholt/.mindroom-chat/docker}"
    base="''${MINDROOM_SYNC_BASE_IMAGE:-mindroom:dev}"
    docs_image="$base-docs" target="$state/target.env"
    protocol_file=src/mindroom/workers/protocol.py
    log() { printf 'mindroom-worker-image-sync: %s\n' "$*" >&2; }
    repo_git() { git -c "safe.directory=$repo" -c core.fsmonitor=false -C "$repo" "$@"; }
    hash_stdin() { sha256sum | cut -d ' ' -f1; }
    parse_protocol() {
      awk '/^WORKER_PROTOCOL_VERSION[[:blank:]]*=/ {
        count++; sub(/^[^=]*=[[:blank:]]*/, ""); sub(/[[:blank:]]*$/, ""); version=$0
      } END { if (count != 1 || version !~ /^[0-9]+$/) exit 1; print version }'
    }
    run_protocol() {
      docker run --pull=never --network=none --read-only --rm --entrypoint cat "$1" "/app/$protocol_file" | parse_protocol
    }
    id_of() { docker image inspect --format '{{.Id}}' "$1" 2>/dev/null; }
    inspect_image() {
      local fields
      # Use typed .ID for images without labels. JSON-quote only these five fields.
      fields=$(docker image inspect --format '{{json .ID}}
        {{json (index .Config.Labels "org.mindroom.source-sha")}}
        {{json (index .Config.Labels "org.mindroom.protocol-version")}}
        {{json (index .Config.Labels "org.mindroom.docs-dockerfile-sha")}}
        {{json (index .Config.Labels "org.mindroom.base-image-id")}}
      ' "$docs_image" 2>/dev/null | jq -rs '
        map(if type == "string" and (test("[^A-Za-z0-9._:+-]") | not) then . else "" end) | join("|")
      ') || fields=
      IFS='|' read -r image_id source_sha image_protocol image_docs_sha image_base_id <<< "$fields"
    }
    source_matches() { [[ -n $image_id && $source_sha == "$target_sha" && $image_protocol == "$target_protocol" ]]; }
    labels_match() { source_matches && [[ $image_docs_sha == "$docs_sha" ]]; }
    base_matches() { local id; [[ -n $image_base_id ]] && id=$(id_of "$base") && [[ $id == "$image_base_id" ]]; }
    exact_docs() { labels_match && base_matches; }
  '';

  hookScript = pkgs.writeShellScript "mindroom-worker-image-hook" (common + ''
    docker() { timeout -k 1s 10s docker "$@"; }
    publish_snapshot() {
      local tmp=
      # Never change target.env without the same directory lock used by promote.
      flock -w 30 8 || { log 'could not lock state directory to publish target.env'; return 1; }
      if target_sha=$(repo_git rev-parse HEAD) && [[ $target_sha =~ ^[a-f0-9]{40}$ ]] &&
        target_protocol=$(parse_protocol < "$repo/$protocol_file") &&
        docs_sha=$(hash_stdin < "$docs/Dockerfile.docs") && [[ $docs_sha =~ ^[a-f0-9]{64}$ ]] &&
        [[ $(repo_git rev-parse HEAD) == "$target_sha" ]] && tmp=$(mktemp "$state/target.XXXXXX") &&
        printf 'TARGET_SHA=%s\nTARGET_PROTOCOL=%s\nDOCS_DOCKERFILE_SHA=%s\n' "$target_sha" "$target_protocol" "$docs_sha" > "$tmp" &&
        chmod 0644 "$tmp" && mv -fT -- "$tmp" "$target"; then return 0; fi
      rm -f -- "$target"
      if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
      log 'could not snapshot the runtime; invalidated its target'; return 1
    } 8<"$state"
    publish_snapshot
    inspect_image
    if exact_docs; then exit 0; fi
    installed=$image_protocol
    if [[ ! $installed =~ ^[0-9]+$ && -n $image_id ]]; then installed=$(run_protocol "$image_id") || installed=; fi
    if [[ $installed == "$target_protocol" ]]; then exec systemctl start --no-block ${syncUnit}; fi
    if timeout 120 systemctl start ${syncUnit}; then exit 0; else rc=$?; fi
    [[ $rc == 124 ]] || exit "$rc"
    log 'warning: timed out waiting for compatible workers; sync continues in systemd'
  '');

  syncScript = pkgs.writeShellScript "mindroom-worker-image-sync" (common + ''
    registry="''${MINDROOM_SYNC_REGISTRY:-ghcr.io/mindroom-ai/mindroom}"
    base_stage="$base-staging" docs_stage="$docs_image-staging"
    snapshot_re=$'^TARGET_SHA=([a-f0-9]{40})\nTARGET_PROTOCOL=([0-9]+)\nDOCS_DOCKERFILE_SHA=([a-f0-9]{64})\n$'
    read_snapshot() {
      snapshot=
      [[ -f $target ]] || return 1
      if IFS= read -r -d "" snapshot < "$target" || [[ ! $snapshot =~ $snapshot_re ]]; then
        log 'invalid target.env; refusing to sync'; return 2
      fi
      target_sha="''${BASH_REMATCH[1]}" target_protocol="''${BASH_REMATCH[2]}" docs_sha="''${BASH_REMATCH[3]}"
    }
    protocol_matches() { local actual; actual=$(run_protocol "$1") && [[ $actual == "$target_protocol" ]]; }
    own_ref() { owned_refs=("$1" "''${owned_refs[@]}"); }
    stage_base() { docker tag "$1" "$base_stage" && own_ref "$base_stage" && base_id=$1; }
    docker_build() {
      # Embedded BuildKit treats bare slice names as root-relative; limit RUN, not dockerd.
      docker build --cgroup-parent=/mindroom.slice/mindroom-docker.slice/${slice}.slice "$@"
    }
    stage_release() {
      local ref preexisting=0 id
      tag=$(repo_git tag --points-at "$target_sha" --list 'v*' | sort -V | tail -n1) || tag=
      [[ -n $tag ]] || tag=$(timeout 15 git -C "$repo" ls-remote --tags origin 'refs/tags/v*' | awk -v sha="$target_sha" '
        $1 == sha && sub(/^refs\/tags\//, "", $2) { sub(/\^\{\}$/, "", $2); print $2 }
      ' | sort -V | tail -n1) || tag=
      [[ -n $tag ]] || return 1
      ref="$registry:$tag-amd64"
      if id_of "$ref" >/dev/null; then preexisting=1; fi
      docker pull "$ref" || return 1
      if (( ! preexisting )); then own_ref "$ref"; fi
      id=$(id_of "$ref") && [[ -n $id ]] && protocol_matches "$id" && stage_base "$id"
    }
    cleanup() {
      local ref
      for ref in "''${owned_refs[@]}"; do docker image rm "$ref" >/dev/null 2>&1 || true; done
    }
    at_target() {
      [[ $(repo_git rev-parse HEAD) == "$target_sha" ]] || { log 'checkout moved; skipping local build'; return 1; }
    }
    save_previous() {
      local old
      if old=$(id_of "$1") && [[ $old != "$2" ]]; then docker tag "$old" "$1-prev"; fi
    }
    promote() {
      flock 8 || return 1
      read_snapshot && [[ $snapshot == "$wanted" ]] || return 75
      save_previous "$base" "$1" || return 1
      if [[ $# == 2 ]]; then save_previous "$docs_image" "$2" || return 1; fi
      docker tag "$1" "$base" || return 1
      if [[ $# == 2 ]]; then docker tag "$2" "$docs_image"; fi
    } 8<"$state"
    sync_pass() {
      local tag version base_id docs_id dockerfile="" digest from_count did_local=0
      inspect_image
      if exact_docs; then return 0; fi
      if labels_match && [[ -n $image_base_id ]] && base_id=$(id_of "$image_base_id") && [[ $base_id == "$image_base_id" ]]; then
        promote "$base_id"
        return "$?"
      fi
      # Preserve every byte through EOF; reject NUL. Build from this same copy.
      if IFS= read -r -d "" dockerfile < "$docs/Dockerfile.docs" ||
        ! digest=$(printf '%s' "$dockerfile" | hash_stdin) || ! from_count=$(grep -cx 'FROM mindroom:dev' <<< "$dockerfile") ||
        [[ $digest != "$docs_sha" || $from_count != 1 ]]; then
        log 'Dockerfile.docs changed or does not have exactly one FROM mindroom:dev line'; return 1
      fi
      if source_matches && [[ $image_docs_sha != "$docs_sha" ]] && base_matches; then
        stage_base "$image_base_id" || return 1
      elif ! stage_release; then
        at_target || return 0
        version="''${tag#v}"
        [[ $version =~ ^[0-9]+(\.[0-9]+)*$ ]] || version="0.0.0+g$target_sha"
        # Keep materialized LFS files, not untracked files; the registry cache is best-effort.
        repo_git ls-tree -rz --name-only "$target_sha" |
          tar -C "$repo" --no-recursion --null -cf - -T - |
          docker_build --cache-from "type=registry,ref=$registry:buildcache-amd64" --build-arg "VERSION=$version" \
            -f local/instances/deploy/Dockerfile.mindroom -t "$base_stage" - || {
              # A failed archive can still leave a tag if Docker built the partial context.
              if [[ ''${PIPESTATUS[2]} == 0 ]]; then own_ref "$base_stage"; fi
              return 70
            }
        own_ref "$base_stage"
        at_target || return 0
        if ! base_id=$(id_of "$base_stage") || ! protocol_matches "$base_id"; then
          log 'local image has wrong or unknown protocol'; return 1
        fi
        did_local=1
      fi
      printf '%s' "$dockerfile" | sed "s|^FROM mindroom:dev$|FROM $base_stage|" | docker_build -f - -t "$docs_stage" \
        --label "org.mindroom.source-sha=$target_sha" --label "org.mindroom.protocol-version=$target_protocol" \
        --label "org.mindroom.docs-dockerfile-sha=$docs_sha" --label "org.mindroom.base-image-id=$base_id" "$docs" || return 1
      own_ref "$docs_stage"
      docs_id=$(id_of "$docs_stage") || return 1
      protocol_matches "$docs_id" || { log 'docs image has wrong or unknown protocol'; return 1; }
      promote "$base_id" "$docs_id" || return "$?"
      if (( did_local )); then docker builder prune -f --keep-storage=30GB || true; fi
    }

    exec 9>>"$state/sync.lock"
    flock -n 9 || exit 0
    for _ in 1 2; do
      read_snapshot || { [[ $? == 1 ]] && exit 0; exit 1; }
      wanted=$snapshot rc=0
      ( owned_refs=(); trap cleanup EXIT; sync_pass ) || rc=$?
      if [[ $rc == 70 ]]; then exit 1; fi # A failed local build is terminal for this job.
      read_snapshot || { [[ $? == 1 ]] && exit 0; exit 1; }
      if [[ $rc != 75 && $snapshot == "$wanted" ]]; then exit "$rc"; fi
    done
    log 'runtime target kept changing; timer will retry'
  '');
in
{
  systemd.slices.${slice} = {
    description = "MindRoom worker image builds";
    sliceConfig = {
      AllowedCPUs = "4-23";
      CPUQuota = "600%";
      CPUWeight = 10;
      IOWeight = 10;
      MemoryMax = "12G";
      # Like mindroom-shells.slice, avoid MemoryHigh stalling the whole slice.
      MemorySwapMax = "0";
    };
  };
  systemd.tmpfiles.rules = [ "d ${stateDir} 0755 basnijholt users -" ];
  systemd.services.mindroom-chat = {
    after = [ "docker.service" ];
    wants = [ "docker.service" ];
    path = tools;
    serviceConfig.TimeoutStartSec = "3min";
    serviceConfig.ExecStartPre = [ "-+${hookScript} --systemd" ];
  };
  systemd.services.mindroom-worker-image-sync = {
    description = "Sync MindRoom worker images to the active runtime snapshot";
    requires = [ "docker.service" ];
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    path = tools ++ (with pkgs; [ gnugrep gnused gnutar ]);
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${syncScript} --systemd";
      User = "basnijholt";
      Group = "users";
      SupplementaryGroups = [ "docker" ];
      Slice = "${slice}.slice";
      Nice = 15;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "20min";
    };
  };
  systemd.timers.mindroom-worker-image-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnBootSec = "10min";
    timerConfig.OnUnitInactiveSec = "10min";
  };
}
