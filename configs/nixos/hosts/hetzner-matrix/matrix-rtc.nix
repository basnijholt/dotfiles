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
  euJwtUnit = config.systemd.services.lk-jwt-service;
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
    livekitUrl = "wss://${siteDomain}/livekit/sfu";
    keyFile = config.age.secrets.livekit-keys.path;
    port = rtcJwtEuPort;
  };
  systemd.services.lk-jwt-service = {
    restartTriggers = [ config.age.secrets.livekit-keys.file ];
    environment = {
      LIVEKIT_JWT_BIND = lib.mkForce "127.0.0.1:${toString rtcJwtEuPort}";
      # Only users of this homeserver may create LiveKit rooms.
      LIVEKIT_FULL_ACCESS_HOMESERVERS = siteDomain;
    };
  };

  # To rotate the US key, deploy sfu-us with the new encrypted key, then deploy
  # hetzner-matrix with the same key so the US issuer and router match the SFU.
  systemd.services.lk-jwt-service-us = {
    restartTriggers = [ config.age.secrets.livekit-keys-us.file ];
    # Reuse the pinned nixpkgs unit's executable and hardening.
    inherit (euJwtUnit)
      description
      documentation
      wantedBy
      wants
      after
      ;
    environment = {
      LIVEKIT_URL = "wss://${sfuUsDomain}";
      LIVEKIT_JWT_BIND = "127.0.0.1:${toString rtcJwtUsPort}";
      LIVEKIT_KEY_FILE = "/run/credentials/lk-jwt-service-us.service/livekit-secrets";
      LIVEKIT_FULL_ACCESS_HOMESERVERS = siteDomain;
    };
    serviceConfig = euJwtUnit.serviceConfig // {
      LoadCredential = [ "livekit-secrets:${config.age.secrets.livekit-keys-us.path}" ];
    };
  };

  services.livekit-sfu-router = {
    enable = true;
    listenPort = rtcJwtPort;
    statusListenPort = rtcRouterStatusPort;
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
