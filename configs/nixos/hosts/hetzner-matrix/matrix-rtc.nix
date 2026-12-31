# MatrixRTC backend for Element Call voice/video calls on mindroom.chat.
#
# LiveKit SFU carries the call media; lk-jwt-service (the MatrixRTC
# authorization service) exchanges Matrix OpenID tokens for LiveKit JWTs.
# Caddy proxies JWT requests to the router, which sends them to a region's
# JWT service. The client discovers the router via org.matrix.msc4143.rtc_foci
# in /.well-known/matrix/client.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  constants = import ./constants.nix;
  inherit (constants)
    siteDomain
    sfuUsDomain
    rtcJwtPort
    rtcJwtEuPort
    rtcJwtUsPort
    rtcRouterStatusPort
    ;
  lkJwtVersion = "0.11.0";
  lkJwtBinary = pkgs.fetchurl {
    url = "https://github.com/element-hq/lk-jwt-service/releases/download/v${lkJwtVersion}/lk-jwt-service_linux_arm64";
    hash = "sha256-KIOYShlycSU+lQuljGOoXpz4Fi5a+USs1XPZk7FmJSc=";
  };
  lkJwtPackage =
    pkgs.runCommand "lk-jwt-service-${lkJwtVersion}"
      {
        meta.mainProgram = "lk-jwt-service";
      }
      ''
        install -Dm0755 ${lkJwtBinary} "$out/bin/lk-jwt-service"
      '';

  euJwtUnit = config.systemd.services.lk-jwt-service;
  rtcIssuerSecret = config.age.secrets.rtc-issuer;
  rtcIssuerCredential = "registration.yaml:${rtcIssuerSecret.path}";
  # Tuwunel's READY notification precedes its HTTP listener and can precede appservice loading.
  waitForRtcMembership = pkgs.writeShellScript "wait-for-rtc-membership" ''
    set -euo pipefail
    for attempt in {1..15}; do
      if ${pkgs.yq-go}/bin/yq -p=yaml -o=json --unwrapScalar=false '.as_token' "$1" 2>/dev/null \
        | ${pkgs.jq}/bin/jq -er 'strings | select(test("\\A[A-Za-z0-9._~+/-]+=*\\z")) | "Authorization: Bearer " + .' 2>/dev/null \
        | ${pkgs.curl}/bin/curl --disable --silent --fail --noproxy '*' --connect-timeout 1 --max-time 2 --header @- \
          'http://127.0.0.1:8008/_matrix/client/unstable/io.element.msc4502/rooms/%21rtc-issuer-readiness%3Areadiness.invalid/is_joined?mxid=%40rtc-issuer-readiness%3Areadiness.invalid' \
        | ${pkgs.jq}/bin/jq -e '.joined == false' >/dev/null 2>&1; then
        exit 0
      fi
      sleep 1
    done
    echo "Tuwunel RTC membership readiness check failed" >&2
    exit 1
  '';
  issuerEnvironment = unit: {
    LIVEKIT_HS_SERVER_NAME = siteDomain;
    LIVEKIT_AS_REGISTRATION_FILE = "/run/credentials/${unit}.service/registration.yaml";
    LIVEKIT_CAN_UPDATE_OWN_METADATA = "true";
    # Joined remote participants can listen, but cannot publish.
    LIVEKIT_REMOTE_CAN_PUBLISH_HOMESERVERS = "";
  };
in
{
  services.livekit = {
    enable = true;
    keyFile = config.age.secrets.livekit-keys.path;
    settings = {
      port = 7880;
      rtc = {
        use_external_ip = true;
        tcp_port = 7881;
        port_range_start = 50100;
        port_range_end = 50200;
      };
      # lk-jwt-service creates rooms for full-access homeservers; without
      # this, the SFU creates a room for anyone holding a valid JWT.
      room.auto_create = false;
    };
  };
  systemd.services.livekit.restartTriggers = [ config.age.secrets.livekit-keys.file ];

  services.lk-jwt-service = {
    enable = true;
    package = lkJwtPackage;
    livekitUrl = "wss://${siteDomain}/livekit/sfu";
    keyFile = config.age.secrets.livekit-keys.path;
    port = rtcJwtEuPort;
  };
  systemd.services.lk-jwt-service = {
    after = [ "tuwunel.service" ];
    wants = [ "tuwunel.service" ];
    restartTriggers = [
      config.age.secrets.livekit-keys.file
      rtcIssuerSecret.file
    ];
    environment = issuerEnvironment "lk-jwt-service" // {
      LIVEKIT_JWT_BIND = lib.mkForce "127.0.0.1:${toString rtcJwtEuPort}";
    };
    serviceConfig = {
      LoadCredential = [ rtcIssuerCredential ];
      ExecStartPre = "${waitForRtcMembership} %d/registration.yaml";
    };
  };

  # To rotate the US key, deploy sfu-us with the new encrypted key, then deploy
  # hetzner-matrix with the same key so the US issuer and router match the SFU.
  systemd.services.lk-jwt-service-us = {
    restartTriggers = [
      config.age.secrets.livekit-keys-us.file
      rtcIssuerSecret.file
    ];
    # Reuse the EU issuer executable and hardening from the nixpkgs module.
    inherit (euJwtUnit)
      description
      documentation
      wantedBy
      wants
      after
      ;
    environment = issuerEnvironment "lk-jwt-service-us" // {
      LIVEKIT_URL = "wss://${sfuUsDomain}";
      LIVEKIT_JWT_BIND = "127.0.0.1:${toString rtcJwtUsPort}";
      LIVEKIT_KEY_FILE = "/run/credentials/lk-jwt-service-us.service/livekit-secrets";
    };
    serviceConfig = euJwtUnit.serviceConfig // {
      LoadCredential = [
        "livekit-secrets:${config.age.secrets.livekit-keys-us.path}"
        rtcIssuerCredential
      ];
    };
  };

  services.livekit-sfu-router = {
    enable = true;
    listenPort = rtcJwtPort;
    statusListenPort = rtcRouterStatusPort;
    roomAliasFormat = "element-v0.11";
    after = [
      "livekit.service"
      "lk-jwt-service.service"
      "lk-jwt-service-us.service"
    ];
    extraRestartTriggers = [
      config.age.secrets.livekit-keys.file
      config.age.secrets.livekit-keys-us.file
    ];
    regions = [
      {
        name = "eu";
        default = true;
        maxParticipants = 200;
        lat = 49.4521;
        lon = 11.0767;
        jwtUrl = "http://127.0.0.1:${toString rtcJwtEuPort}";
        livekitHttpUrl = "http://127.0.0.1:7880";
        keyFile = config.age.secrets.livekit-keys.path;
      }
      {
        name = "us";
        default = false;
        maxParticipants = 30;
        lat = 47.6062;
        lon = -122.3321;
        jwtUrl = "http://127.0.0.1:${toString rtcJwtUsPort}";
        # Use the same IP-restricted HTTPS endpoint for RoomService as the US JWT issuer.
        livekitHttpUrl = "https://${sfuUsDomain}";
        keyFile = config.age.secrets.livekit-keys-us.path;
        mediaTcpHost = sfuUsDomain;
        mediaTcpPort = 7881;
      }
    ];
  };

  # WebRTC media goes directly to the SFU, not through Caddy.
  networking.firewall = {
    allowedTCPPorts = [ 7881 ];
    allowedUDPPortRanges = [
      {
        from = 50100;
        to = 50200;
      }
    ];
  };
}
