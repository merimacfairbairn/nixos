{
  inputs = {
    # Essentials
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-stable.url = "github:nixos/nixpkgs/nixos-26.05";
    # Only for station01's Chromium: the profile coming from Arch was written by 159 and an older one may refuse it.
    # Drop this (and its use in hosts/station01/apps.nix) once nixpkgs itself has moved past this revision.
    nixpkgs-chromium.url = "github:nixos/nixpkgs/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6";

    flake-parts.url = "github:hercules-ci/flake-parts";
    import-tree.url = "github:vic/import-tree";

    wrappers = {
      url = "github:nix-community/nix-wrapper-modules";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Apps
    nvim.url = "github:merimacfairbairn/nvim";

    hyprland = {
      url = "github:merimacfairbairn/hypr";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    quickshell = {
      url = "github:merimacfairbairn/quickshell";
      flake = false;
    };

    otter-launcher = {
      url = "github:kuokuo123/otter-launcher";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Hermes Agent: pinned to the release running on the Arch install (`hermes --version`). Never
    # older: a state.db written by a newer Hermes is a data-loss risk for an older one. Bump the
    # version override in modules/features/hermes/default.nix together with this tag. No nixpkgs
    # follows on purpose: upstream's uv2nix Python set is only tested against its own locked nixpkgs.
    hermes-agent.url = "github:NousResearch/hermes-agent/v1.0.8";

    # Zen browser (not in nixpkgs). Same official release tarball as Arch's zen-browser-bin, so the
    # restored profile opens without a downgrade. `nix flake update zen-browser` to follow releases.
    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Additional dependencies
    preservation.url = "github:nix-community/preservation";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote/v1.2.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs: inputs.flake-parts.lib.mkFlake {inherit inputs;} (inputs.import-tree ./modules);
}
