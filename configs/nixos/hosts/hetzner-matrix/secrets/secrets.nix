let
  bas = (import ../../../common/ssh-keys.nix).userKeys.bas;
  hetznerMatrixHost = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMDyg4UMEpOKrNPDQV9iXB4Fnu583xb6MJpASHgfzHKM root@hetzner-bootstrap";
  sfuUsHost = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGj6uyGW1xmmBBzwEelyNjEuhxzASUI09KjzQKNLBOEp root@sfu-us";
  recipients = [ bas hetznerMatrixHost ];
in
{
  "registration-token.age".publicKeys = recipients;
  "google-oauth-client-secret.age".publicKeys = recipients;
  "livekit-keys.age".publicKeys = recipients;
  "rtc-issuer.age".publicKeys = recipients;
  "livekit-keys-us.age".publicKeys = [ bas hetznerMatrixHost sfuUsHost ];
  "sso-google-secret.age".publicKeys = recipients;
  "sso-github-secret.age".publicKeys = recipients;
  "sso-apple-secret.age".publicKeys = recipients;
  "sygnal-env.age".publicKeys = recipients;
  "sygnal-apns-key.age".publicKeys = recipients;
  "sygnal-fcm-service-account.age".publicKeys = recipients;
  "signal-appservice-env.age".publicKeys = recipients;
  "whatsapp-appservice-env.age".publicKeys = recipients;
  "telegram-appservice-env.age".publicKeys = recipients;
  "imessage-appservice-env.age".publicKeys = recipients;
  "doublepuppet-appservice-env.age".publicKeys = recipients;
}
