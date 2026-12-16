{
  inputs,
  moduleWithSystem,
  ...
}: {
  flake.modules.nixos.nix = moduleWithSystem ({self', ...}: {
    pkgs,
    config,
    ...
  }: {
    nix = {
      settings = {
        cores = 6;
        trusted-users = ["root" "${config.preferences.mainUser.username}"];
        download-buffer-size = 524288000;
        experimental-features = [
          "nix-command"
          "flakes"
        ];
      };

      # Garbage collection is handled by programs.nh.clean below (keeps 3 + 14 days of generations);
      # nix.gc would race it with a stricter policy (NixOS warns when both are enabled).
      optimise.automatic = true;

      nixPath = ["nixpkgs=${inputs.nixpkgs}"];
    };

    programs.nh = {
      enable = true;
      package = self'.packages.nh; # your wrapped nh
      clean = {
        enable = true;
        dates = "weekly"; # or "daily"
        extraArgs = "--keep-since 14d --keep 3";
      };
    };

    nixpkgs.config.allowUnfree = true;

    # Nix tooling
    environment.systemPackages = with pkgs; [
      nixd
      alejandra
      self'.packages.nh
    ];
  });

  perSystem = {
    pkgs,
    flakeLocation,
    ...
  }: {
    _module.args = {
      flakeLocation = builtins.getEnv "PWD";
    };

    packages.nh = inputs.wrappers.lib.wrapPackage {
      inherit pkgs;

      package = pkgs.nh;
      env = {
        "NH_FLAKE" = flakeLocation;
      };
    };
  };
}
