{ ... }:

{
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  age.secrets = {
    imessage-appservice-env-tuwunel = {
      file = ./secrets/imessage-appservice-env.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    imessage-appservice-env-wsproxy = {
      file = ./secrets/imessage-appservice-env.age;
      mode = "0400";
    };
    doublepuppet-appservice-env-tuwunel = {
      file = ./secrets/doublepuppet-appservice-env.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    registration-token = {
      file = ./secrets/registration-token.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    rtc-issuer = {
      file = ./secrets/rtc-issuer.age;
      owner = "root";
      group = "root";
      mode = "0400";
    };
    livekit-keys = {
      file = ./secrets/livekit-keys.age;
      mode = "0400";
    };
    livekit-keys-us = {
      file = ./secrets/livekit-keys-us.age;
      mode = "0400";
    };
    registration-token-provisioning = {
      file = ./secrets/registration-token.age;
      owner = "mindroom-local-provisioning";
      group = "mindroom-local-provisioning";
      mode = "0400";
    };
    google-oauth-client-secret = {
      file = ./secrets/google-oauth-client-secret.age;
      owner = "mindroom-local-provisioning";
      group = "mindroom-local-provisioning";
      mode = "0400";
    };
    registration-token-demo = {
      file = ./secrets/registration-token.age;
      owner = "tuwunel-demo";
      group = "tuwunel-demo";
      mode = "0400";
    };
    sso-google-secret = {
      file = ./secrets/sso-google-secret.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    sso-github-secret = {
      file = ./secrets/sso-github-secret.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    sso-apple-secret = {
      file = ./secrets/sso-apple-secret.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    sygnal-env = {
      file = ./secrets/sygnal-env.age;
      owner = "root";
      group = "root";
      mode = "0400";
    };
    sygnal-apns-key = {
      file = ./secrets/sygnal-apns-key.age;
      owner = "root";
      group = "root";
      mode = "0400";
    };
    sygnal-fcm-service-account = {
      file = ./secrets/sygnal-fcm-service-account.age;
      owner = "root";
      group = "root";
      mode = "0400";
    };
    signal-appservice-env-tuwunel = {
      file = ./secrets/signal-appservice-env.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    signal-appservice-env-mautrix = {
      file = ./secrets/signal-appservice-env.age;
      owner = "mautrix-signal";
      group = "mautrix-signal";
      mode = "0400";
    };
    whatsapp-appservice-env-tuwunel = {
      file = ./secrets/whatsapp-appservice-env.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    whatsapp-appservice-env-mautrix = {
      file = ./secrets/whatsapp-appservice-env.age;
      owner = "mautrix-whatsapp";
      group = "mautrix-whatsapp";
      mode = "0400";
    };
    telegram-appservice-env-tuwunel = {
      file = ./secrets/telegram-appservice-env.age;
      owner = "tuwunel";
      group = "tuwunel";
      mode = "0400";
    };
    telegram-appservice-env-mautrix = {
      file = ./secrets/telegram-appservice-env.age;
      owner = "mautrix-telegram";
      group = "mautrix-telegram";
      mode = "0400";
    };
  };
}
