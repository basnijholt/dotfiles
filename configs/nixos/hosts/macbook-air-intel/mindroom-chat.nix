{
  appimageTools,
  fetchurl,
  util-linux,
}:
let
  pname = "mindroom-chat";
  version = "2026.12.244";
  src = fetchurl {
    url = "https://github.com/mindroom-ai/mindroom-chat/releases/download/v${version}/MindRoom-Chat-x86_64.AppImage";
    hash = "sha256-cqNR9Sb/DTtji0fnde1s4y0T/dBLNU2SwyvOPFRm7ck=";
  };
  contents = appimageTools.extract { inherit pname version src; };
in
appimageTools.wrapType2 {
  inherit pname version src;
  # AppRun checks for user namespaces with unshare before enabling the sandbox.
  extraPkgs = _: [ util-linux ];
  extraInstallCommands = ''
    install -Dm644 ${contents}/${pname}.desktop "$out/share/applications/${pname}.desktop"
    substituteInPlace "$out/share/applications/${pname}.desktop" \
      --replace-fail 'Exec=AppRun' 'Exec=${pname}'
    cp -r ${contents}/usr/share/icons "$out/share/"
  '';
}
