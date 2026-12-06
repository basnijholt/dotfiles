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
  euJwtUnit = config.systemd.services.lk-jwt-service;
  routerPython = pkgs.python3.withPackages (ps: [
    ps.aiohttp
    ps.maxminddb
    ps.pyjwt
  ]);
  routerCredentials = "/run/credentials/livekit-sfu-router.service";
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

  systemd.services.livekit-sfu-router = {
    description = "MatrixRTC regional LiveKit SFU router";
    restartTriggers = [
      config.age.secrets.livekit-keys.file
      config.age.secrets.livekit-keys-us.file
    ];
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "livekit.service"
      "lk-jwt-service.service"
      "lk-jwt-service-us.service"
    ];
    environment = {
      LISTEN_HOST = "127.0.0.1";
      LISTEN_PORT = toString rtcJwtPort;
      STATUS_LISTEN_HOST = "127.0.0.1";
      STATUS_LISTEN_PORT = toString rtcRouterStatusPort;
      GEOIP_DB_PATH = "${pkgs.dbip-city-lite}/share/dbip/dbip-city-lite.mmdb";
      REGIONS_JSON = builtins.toJSON [
        {
          name = "eu";
          jwt_url = "http://127.0.0.1:${toString rtcJwtEuPort}";
          livekit_http_url = "http://127.0.0.1:7880";
          key_file = "${routerCredentials}/livekit-keys-eu";
          lat = 49.4521;
          lon = 11.0767;
          max_participants = 200;
          default = true;
          media_tcp_host = null;
          media_tcp_port = null;
        }
        {
          name = "us";
          jwt_url = "http://127.0.0.1:${toString rtcJwtUsPort}";
          livekit_http_url = "https://${sfuUsDomain}";
          key_file = "${routerCredentials}/livekit-keys-us";
          lat = 47.6740;
          lon = -122.1215;
          max_participants = 30;
          default = false;
          media_tcp_host = sfuUsDomain;
          media_tcp_port = 7881;
        }
      ];
    };
    serviceConfig = {
      ExecStart = "${routerPython}/bin/python ${./livekit-sfu-router.py}";
      LoadCredential = [
        "livekit-keys-eu:${config.age.secrets.livekit-keys.path}"
        "livekit-keys-us:${config.age.secrets.livekit-keys-us.path}"
      ];
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      LockPersonality = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      Restart = "on-failure";
      RestartSec = 5;
      UMask = "077";
    };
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
