# Desktop package list and Homebrew maintenance policy.
{ config, lib, pkgs, ... }:

{
  # Casks a host leaves out of the shared list below
  options.local.skipCasks = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
  };

  # Homebrew activation can zap unmanaged packages.
  config.services.comin.deployConfirmer.mode = "manual";

  config.homebrew = {
    enable = true;
    onActivation = {
      autoUpdate = true;
      # Homebrew 6 deprecated `brew bundle --cleanup`; --force-cleanup is the
      # supported install-time equivalent. Keep --zap for cask cleanup.
      cleanup = "none";
      extraFlags = [ "--force-cleanup" "--zap" ];
      upgrade = true;
    };

    # Homebrew 6 requires explicit trust for third-party formulae and casks. nix-darwin
    # does not expose Homebrew Bundle's `trusted` option yet.
    extraConfig = ''
      brew "hashicorp/tap/terraform", trusted: true
      cask "basnijholt/tap/agent-cli", trusted: true # AI agent CLI
      cask "mindroom-ai/tap/mindroom-chat", trusted: true # MindRoom chat
    '';

    # CLI Tools (Part 1)
    brews = [
      "age" # File encryption
      "asciinema" # Terminal recorder
      "atuin" # Shell history sync tool
      "autossh" # Automatically restart SSH sessions
      "bandwhich" # Per-process network monitor
      "bat" # Better cat with syntax highlighting
      "blueutil" # Bluetooth utility
      "btop" # System monitor
      "cloudflared" # Cloudflare tunnel
      "cmake" # Build system
      "cmatrix" # Matrix-style screen animation
      "coreutils" # GNU core utilities
      "create-dmg" # DMG creator
      "d2" # Diagram scripting language
      "eza" # ls alternative
      "fastlane" # Mobile app deployment automation
      "ffmpeg" # Multimedia framework
      "findutils" # GNU find utilities
      "fzf" # Fuzzy finder
      "gh" # GitHub CLI
      "gifsicle" # GIF manipulator
      "git-extras" # Additional git commands
      "git-lfs" # Git large file storage
      "git-secret" # Secret files in git
      "git" # Version control
      "gnu-sed" # GNU version of sed
      "gnupg" # GnuPG encryption
      "go" # Go programming language
      "gping" # Ping with graph
      "graphviz" # Graph visualization
      "grep" # GNU grep
      "htop" # Process viewer
      "hugo" # Static site generator
      "imagemagick" # Image manipulation
      "incus" # Container hypervisor
      "iperf" # Network bandwidth tool
      "iperf3" # Network bandwidth tool v3
      "jq" # JSON processor
      "just" # Command runner
      "keychain" # SSH/GPG key manager
      "lazygit" # Git TUI
      "lego" # Let's Encrypt client
      "meson" # Build system
      "micro" # Terminal-based text editor
      "mosh" # Mobile shell
      "nano" # Text editor
      "neovim" # Text editor
      "nmap" # Network scanner
      "node" # JavaScript runtime
      "ollama" # Ollama LLMs
      "opencode" # Open source coding agent CLI
      "openjdk" # Java development kit
      "openssh" # OpenSSH 10.6+ for ssh-mldsa44-ed25519 keys (Apple's is older)
      "pandoc" # Document converter
      "parallel" # GNU parallel
      "pipx" # Python app installer
      "portaudio" # Audio I/O library
      "procs" # Modern ps replacement
      "pwgen" # Password generator
      "qemu" # Emulator
      "rbenv" # Ruby version manager
      "rclone" # Cloud storage sync
      "rsync" # File sync tool
      "ruby" # Ruby programming language
      "rustup" # Rust toolchain installer
      "ssh-copy-id" # SSH public key installer
      "starship" # Shell prompt
      "superfile" # Modern terminal file manager
      "swiftformat" # Swift code formatter
      "tealdeer" # Fast alternative to tldr
      "terminal-notifier" # macOS notification tool
      "tokei" # Code statistics
      "tmux" # Terminal multiplexer
      "tre-command" # Tree command, improved
      "tree" # Directory listing
      "typst" # Markup-based typesetting
      "vsftpd" # FTP server
      "wget" # File downloader
      "yq" # YAML processor
      "zellij" # Terminal workspace
      "zsh" # Shell
    ] ++ (
      if config.privacyApps then
        [ ]
      else
        [
          "llvm@17" # LLVM toolchain
          "protobuf" # Protocol Buffers
          "slackdump" # Slack archiver
        ]
    );

    # GUI Applications (Casks)
    casks = lib.subtractLists config.local.skipCasks ([
      "1password-cli" # 1Password CLI
      "adobe-creative-cloud" # Adobe suite
      "airflow" # Video transcoder
      "azure-cli" # Microsoft Azure CLI
      "balenaetcher" # USB image writer
      "block-goose" # open source AI agent
      "brave-browser" # Web browser
      "cryptomator" # File encryption
      "grok-build-app" # Grok Build editor (cask renamed from cursor)
      "cyberduck" # FTP client
      "db-browser-for-sqlite" # SQLite browser
      "eqmac" # Audio equalizer
      "firefox" # Web browser
      "flux-app" # Screen color adjuster
      "font-fira-code" # Programming font
      "font-fira-mono-nerd-font" # Nerd font
      "foobar2000" # Music player
      "ghostty" # Terminal emulator
      "git-credential-manager" # Git credential helper
      "github" # GitHub desktop
      "google-earth-pro" # 3D earth viewer
      "granola" # AI meeting notes
      "handbrake-app" # Video transcoder
      "inkscape" # Vector graphics editor
      "istat-menus" # System monitor
      "iterm2" # Terminal emulator
      "thaw" # Menu bar manager
      "karabiner-elements" # Keyboard customizer
      "keepingyouawake" # Prevent sleep
      "licecap" # Screen recorder
      "lulu" # Firewall
      "macfuse" # Filesystem in userspace
      "mactracker" # Apple product database
      "microsoft-auto-update" # Microsoft updater
      "microsoft-azure-storage-explorer" # Azure storage tool
      "microsoft-office" # Office suite
      "microsoft-teams" # Team communication
      "monitorcontrol" # External display control
      "mounty" # NTFS mounter
      "musicbrainz-picard" # Music tagger
      "obs" # Streaming software
      "obsidian" # Note taking app
      "onyx" # System maintenance
      "proton-mail-bridge" # ProtonMail bridge
      "quicklook-video" # Video QuickLook
      "raycast" # Productivity tool
      "rectangle" # Window manager
      "rex-app" # Terminal multiplexer
      "rotki" # Portfolio tracker
      "sabnzbd" # Usenet client
      "scroll-reverser" # Scroll direction control
      "selfcontrol" # Website blocker
      "slack" # Slack chat
      "sloth" # Process monitor
      "spotify" # Music streaming
      "steam" # Game platform
      # "stolendata-mpv" # Media player
      "submariner" # Subsonic music client
      "switchresx" # Display manager
      "syncthing-app" # File synchronization
      "tailscale-app" # VPN service
      "teamviewer" # Remote control
      "telegram" # Messenger
      "tunnelblick" # OpenVPN client
      "unclack" # Mute keyboard sounds
      "universal-media-server" # Media server
      "visual-studio-code" # Code editor
      "vlc" # Media player
      "wezterm" # Terminal emulator
    ]
    ++ (
      if config.privacyApps then
        [
          "1password" # Password manager
          "google-chrome" # Web browser
          "mullvad-vpn" # VPN client
          "signal" # Secure messenger
          "tor-browser" # Private browser
          "zoom" # Video conferencing
        ]
      else
        [
          "gcloud-cli" # Google Cloud CLI
          "google-drive" # Cloud storage
          "xquartz" # X11 server
        ]
    ));

    # Additional repositories
    taps = [
      "hashicorp/tap" # For Terraform
      "basnijholt/tap" # For agent-cli
      "mindroom-ai/tap" # For MindRoom chat
    ];
  };
}
