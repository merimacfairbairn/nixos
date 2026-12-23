{...}: {
  # Programs of the Arch install that no other module brings (compared package by package on 2026-12-23).
  # Their settings and data are preserved in state.nix; without this file the data was there but not the apps.
  flake.modules.nixos.station01Apps = {pkgs, ...}: {
    environment.systemPackages = with pkgs; [
      # Apps
      obsidian # the vault ~/.hermes/brain
      chromium # also the agents' browser, through the wrapper ~/.local/bin/chromium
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

      # Wayland clipboard and screenshots
      wl-clipboard
      grim
      slurp

      # Network checks
      ethtool
      traceroute
      speedtest-cli
    ];
  };
}
