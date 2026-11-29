{ pkgs, ... }:
let
  stateDir = "/var/lib/mindroom-worker-image-sync";
  slice = "mindroom-docker-build";
  syncUnit = "mindroom-worker-image-sync.service";
  tools = with pkgs; [ coreutils docker gawk git jq util-linux ];
  common = ''
    shopt -s -o errexit nounset pipefail
    export LC_ALL=C GIT_NO_LAZY_FETCH=1
    state="''${MINDROOM_SYNC_STATE_DIR:-${stateDir}}"
    repo="''${MINDROOM_SYNC_REPO:-/srv/mindroom}"
    docs="''${MINDROOM_SYNC_DOCS_DIR:-/home/basnijholt/.mindroom-chat/docker}"
    base="''${MINDROOM_SYNC_BASE_IMAGE:-mindroom:dev}"
    docs_image="$base-docs" target="$state/target.env"
    protocol_file=src/mindroom/workers/protocol.py
    sha_re='^[a-f0-9]{40}$'
    log() { printf 'mindroom-worker-image-sync: %s\n' "$*" >&2; }
    fail() { log "$*"; return 1; }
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
    inspect_image() {
      local fields
      # JSON-quote selected fields; never emit the full image environment.
      fields=$(docker image inspect --format '{{json .ID}}
        {{json (index .Config.Labels "org.mindroom.source-sha")}}
        {{json (index .Config.Labels "org.mindroom.protocol-version")}}
        {{json (index .Config.Labels "org.mindroom.docs-dockerfile-sha")}}
        {{json (index .Config.Labels "org.mindroom.base-image-id")}}
        {{range .Config.Env}}{{if eq (index (split . "=") 0) "SETUPTOOLS_SCM_PRETEND_VERSION"}} {{json .}}{{end}}{{end}}
      ' "$1" 2>/dev/null | jq -rs '
        .[:5] + [(if length == 6 then .[5] | ltrimstr("SETUPTOOLS_SCM_PRETEND_VERSION=") else "" end)]
        | map(if type == "string" and (test("[^A-Za-z0-9._:+-]") | not) then . else "" end) | join("|")
      ') || fields=
      # Only the sync uses image_base_id, to select the docs-only path.
      # shellcheck disable=SC2034
      IFS='|' read -r image_id source_sha image_protocol image_docs_sha image_base_id scm_version <<< "$fields"
    }
    local_version_commit() { repo_git rev-parse --verify "refs/tags/v$1^{commit}" 2>/dev/null; }
    installed_protocol() {
      local commit
      if [[ $image_protocol =~ ^[0-9]+$ ]]; then printf '%s\n' "$image_protocol"
      elif [[ -z $image_id ]]; then return 1
      elif [[ -n $scm_version ]] && commit=$(local_version_commit "$scm_version"); then
        repo_git show --no-textconv "$commit:$protocol_file" | parse_protocol
      else run_protocol "$image_id"
      fi
    }
    source_matches() { [[ $source_sha == "$target_sha" && $image_protocol == "$target_protocol" ]]; }
    exact_docs() { source_matches && [[ $image_docs_sha == "$docs_sha" ]]; }
  '';

  hookScript = pkgs.writeShellScript "mindroom-worker-image-hook" (common + ''
    docker() { timeout -k 1s 10s docker "$@"; }
    # The directory lock also serializes the sync's final check and live retags.
    publish_snapshot() {
      local tmp=
      flock 8
      if target_sha=$(repo_git rev-parse HEAD) && [[ $target_sha =~ $sha_re ]] &&
        target_protocol=$(parse_protocol < "$repo/$protocol_file") &&
        docs_sha=$(hash_stdin < "$docs/Dockerfile.docs") && [[ $docs_sha =~ ^[a-f0-9]{64}$ ]] &&
        [[ $(repo_git rev-parse HEAD) == "$target_sha" ]] && tmp=$(mktemp "$state/target.XXXXXX") &&
        printf 'TARGET_SHA=%s\nTARGET_PROTOCOL=%s\nDOCS_DOCKERFILE_SHA=%s\n' "$target_sha" "$target_protocol" "$docs_sha" > "$tmp" &&
        chmod 0644 "$tmp" && mv -fT -- "$tmp" "$target"; then
        return 0
      fi
      rm -f -- "$target"
      if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
      fail 'could not snapshot the runtime; invalidated its target'
    } 8<"$state"

    publish_snapshot
    inspect_image "$docs_image"
    if exact_docs; then exit 0; fi
    if installed=$(installed_protocol) && [[ $installed == "$target_protocol" ]]; then
      exec systemctl start --no-block ${syncUnit}
    fi
    rc=0
    timeout 120 systemctl start ${syncUnit} || rc=$?
    if [[ $rc == 124 ]]; then
      log 'warning: timed out waiting for compatible workers; sync continues in systemd'
      rc=0
    fi
    # Chat opens the checkout only after the hook returns. Refresh without waiting again.
    if [[ $(repo_git rev-parse HEAD) != "$target_sha" ]]; then
      publish_snapshot
      systemctl start --no-block ${syncUnit} || log 'could not queue sync for refreshed target'
    fi
    exit "$rc"
  '');

  syncScript = pkgs.writeShellScript "mindroom-worker-image-sync" (common + ''
    registry="''${MINDROOM_SYNC_REGISTRY:-ghcr.io/mindroom-ai/mindroom}"
    base_stage="$base-staging" docs_stage="$docs_image-staging"
    snapshot_re=$'^TARGET_SHA=([a-f0-9]{40})\nTARGET_PROTOCOL=([0-9]+)\nDOCS_DOCKERFILE_SHA=([a-f0-9]{64})\n$'
    read_snapshot() {
      snapshot=
      [[ -f $target ]] || return 1
      if IFS= read -r -d "" snapshot < "$target" || [[ ! $snapshot =~ $snapshot_re ]]; then
        log 'invalid target.env; refusing to sync'
        return 2
      fi
      target_sha="''${BASH_REMATCH[1]}" target_protocol="''${BASH_REMATCH[2]}" docs_sha="''${BASH_REMATCH[3]}"
    }
    id_of() { docker image inspect --format '{{.Id}}' "$1" 2>/dev/null; }
    remote_tags() { timeout 15 git -c core.fsmonitor=false -C "$repo" ls-remote --tags origin "$@"; }
    protocol_matches() {
      local actual
      actual=$(run_protocol "$1") && [[ $actual == "$target_protocol" ]]
    }
    stage_base() { docker tag "$1" "$base_stage" && owned_refs+=("$base_stage"); }
    pull_image() {
      local preexisting=0
      if id_of "$1" >/dev/null; then preexisting=1; fi
      docker pull "$1" || return 1
      if (( ! preexisting )); then owned_refs+=("$1"); fi
    }
    cleanup() {
      local i
      for ((i = ''${#owned_refs[@]} - 1; i >= 0; i--)); do
        docker image rm "''${owned_refs[i]}" >/dev/null 2>&1 || true
      done
    }
    docker_build() {
      # Embedded BuildKit treats bare slice names as root-relative; limit RUN, not dockerd.
      docker build --cgroup-parent=/mindroom.slice/mindroom-docker.slice/${slice}.slice "$@"
    }
    registry_base() {
      local ref id tag_sha proposed="$target_sha"
      tag=$(repo_git tag --points-at "$target_sha" --list 'v*' | sort -V | tail -n1) || tag=
      [[ -n $tag ]] || tag=$(remote_tags 'refs/tags/v*' | awk -v sha="$target_sha" '
        $1 == sha && sub(/^refs\/tags\//, "", $2) { sub(/\^\{\}$/, "", $2); print $2 }
      ' | sort -V | tail -n1) || tag=
      ref="$registry:$tag-amd64"
      [[ -n $tag ]] && pull_image "$ref" && id=$(id_of "$ref") &&
        [[ -n $id ]] && protocol_matches "$id" && stage_base "$id" && return 0
      ref="$registry:amd64"
      pull_image "$ref" || return 1
      inspect_image "$ref"
      [[ -n $image_id && $scm_version =~ ^[0-9][A-Za-z0-9._+-]*$ ]] && protocol_matches "$image_id" || return 1
      ref="refs/tags/v$scm_version"
      tag_sha=$(local_version_commit "$scm_version") || tag_sha=$(remote_tags "$ref" "$ref^{}" | awk -v ref="$ref" '
        $2 == ref { plain=$1 } $2 == ref "^{}" { peeled=$1 } END { print (peeled ? peeled : plain) }
      ') || tag_sha=
      [[ $tag_sha =~ $sha_re ]] || tag_sha=
      if [[ -z $tag_sha ]] || ! repo_git cat-file -e "$tag_sha^{commit}" 2>/dev/null ||
        ! repo_git merge-base --is-ancestor "$target_sha" "$tag_sha"; then
        [[ $installed != "$target_protocol" ]] || return 1
        proposed="''${tag_sha:-ghcr-amd64-$scm_version}"
      fi
      stage_base "$image_id" && stamp_sha=$proposed
    }
    at_target() {
      [[ $(repo_git rev-parse HEAD) == "$target_sha" ]] || fail 'checkout moved; skipping local build for this snapshot'
    }
    build_base() {
      local version="''${tag#v}"
      [[ $version =~ ^[0-9]+(\.[0-9]+)*$ ]] || version="0.0.0+g$target_sha"
      docker_build "$@" --build-arg "VERSION=$version" -t "$base_stage" \
        -f "$repo/local/instances/deploy/Dockerfile.mindroom" "$repo"
    }
    save_previous() {
      local old
      if old=$(id_of "$1") && [[ $old != "$2" ]]; then docker tag "$old" "$1-prev"; fi
    }
    promote() {
      flock 8 || return 1
      read_snapshot && [[ $snapshot == "$wanted" ]] || return 75
      save_previous "$base" "$staged_base_id" && save_previous "$docs_image" "$staged_docs_id" &&
        docker tag "$base_stage" "$base" && docker tag "$docs_stage" "$docs_image"
    } 8<"$state"
    sync_pass() {
      local installed tag stamp_sha="$target_sha" staged_base_id staged_docs_id DID_LOCAL_BUILD=0
      local dockerfile="" digest from_count
      inspect_image "$docs_image"
      if exact_docs; then return 0; fi
      installed=$(installed_protocol) || installed=
      # Preserve every byte through EOF; reject NUL. Build from this same copy.
      if IFS= read -r -d "" dockerfile < "$docs/Dockerfile.docs" ||
        ! digest=$(printf '%s' "$dockerfile" | hash_stdin) || ! from_count=$(grep -cx 'FROM mindroom:dev' <<< "$dockerfile") ||
        [[ $digest != "$docs_sha" || $from_count != 1 ]]; then
        fail 'Dockerfile.docs changed or does not have exactly one FROM mindroom:dev line'
        return 1
      fi
      if source_matches && [[ -n $image_base_id && $(id_of "$base") == "$image_base_id" ]]; then
        stage_base "$image_base_id" || return 1
      elif ! registry_base; then
        if [[ $installed == "$target_protocol" ]]; then
          log "waiting for GHCR image for $target_sha (protocol $target_protocol already satisfied)"
          return 0
        fi
        at_target || return 0
        if ! build_base --cache-from "type=registry,ref=$registry:buildcache-amd64"; then
          at_target || return 0
          build_base || return 1
        fi
        owned_refs+=("$base_stage")
        at_target || return 0
        protocol_matches "$base_stage" || { fail 'local image has wrong or unknown protocol'; return 1; }
        DID_LOCAL_BUILD=1
      fi
      staged_base_id=$(id_of "$base_stage") || return 1
      printf '%s' "$dockerfile" | sed "s|^FROM mindroom:dev$|FROM $base_stage|" | docker_build -f - -t "$docs_stage" \
        --label "org.mindroom.source-sha=$stamp_sha" --label "org.mindroom.protocol-version=$target_protocol" \
        --label "org.mindroom.docs-dockerfile-sha=$docs_sha" --label "org.mindroom.base-image-id=$staged_base_id" "$docs" || return 1
      owned_refs+=("$docs_stage")
      staged_docs_id=$(id_of "$docs_stage") || return 1
      promote || return "$?"
      if (( DID_LOCAL_BUILD )); then docker builder prune -f --keep-storage=30GB || true; fi
    }

    exec 9>>"$state/sync.lock"
    flock -n 9 || exit 0
    for _ in 1 2; do
      read_snapshot || { [[ $? == 1 ]] && exit 0; exit 1; }
      wanted=$snapshot rc=0
      ( owned_refs=(); trap cleanup EXIT; sync_pass ) || rc=$?
      # Recheck on early exits too: a restart may have coalesced with this job.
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
    path = tools ++ [ pkgs.systemd ];
    serviceConfig.TimeoutStartSec = "3min";
    serviceConfig.ExecStartPre = [ "-+${hookScript}" ];
  };
  systemd.services.mindroom-worker-image-sync = {
    description = "Sync MindRoom worker images to the active runtime snapshot";
    requires = [ "docker.service" ];
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    path = tools ++ (with pkgs; [ gnugrep gnused openssh ]);
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${syncScript}";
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
