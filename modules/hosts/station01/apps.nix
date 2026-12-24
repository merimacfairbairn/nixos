{inputs, ...}: {
  # Programs of the Arch install that no other module brings (compared package by package on 2026-12-23).
  # Their settings and data are preserved in state.nix; without this file the data was there but not the apps.
  flake.modules.nixos.station01Apps = {pkgs, ...}: {
    environment.systemPackages = with pkgs; [
      # Apps
      obsidian # the vault ~/.hermes/brain
      inputs.nixpkgs-chromium.legacyPackages.${pkgs.stdenv.hostPlatform.system}.chromium # also the agents' browser, through the wrapper ~/.local/bin/chromium
      libreoffice
      claude-code
      opencode
      swayimg

      # Tools the agents, their skills and cron scripts call, and everyday shell tools
      gh
      ripgrep
      fd
      jq
      fzf
      ffmpeg
      sqlite
      nodejs
      uv
      restic
      docker-compose
      htop
      tree
      zip
      tealdeer
      immich-go
      nixfmt
      file
      openssl
      poppler-utils # pdftotext, pdftoppm: the agents' PDF and Office skills
      qpdf
      tesseract # text from scans
      shellcheck
      socat
      lm_sensors # `sensors`: the watchdog's CPU temperature check
      pciutils

      # C compiler: ~/Sync/Projects/c, Neovim's treesitter parsers, Python packages without a wheel
      gcc
      gnumake

      # Wayland clipboard and screenshots
      wl-clipboard
      grim
      slurp

      # Network checks
      ethtool
      traceroute
      speedtest-cli

      # Keyboard firmware (Corne; the firmware checkout is ~/Downloads/qmk_firmware) and mouse settings (G502)
      qmk
      piper

      mullvad-vpn # the desktop app
    ];

    # udev rules so the user can flash QMK keyboards without root, and the daemon behind Piper.
    hardware.keyboard.qmk.enable = true;
    services.ratbagd.enable = true;

    # Mullvad with its desktop app. Its account and settings live in /etc/mullvad-vpn. While it is connected,
    # its firewall blocks Tailscale traffic: the phones and server01 can't reach this PC until it disconnects.
    services.mullvad-vpn.enable = true; # the daemon and the `mullvad` command; the app is a separate package

    # Printing. Network printers are found over mDNS and used driverless (IPP Everywhere, AirPrint). cups-browsed
    # stays off: CUPS finds them itself, and it had a remote code execution hole (CVE-2024-47176).
    services.printing = {
      enable = true;
      browsed.enable = false;
    };
    services.avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = true;
    };
    programs.system-config-printer.enable = true;

    preservation.preserveAt."/persist".directories = [
      "/etc/mullvad-vpn"
      "/var/cache/mullvad-vpn"
      "/var/lib/cups"
    ];
  };
}
