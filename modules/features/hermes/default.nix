{
  self,
  moduleWithSystem,
  ...
}: {
  # Hermes Agent as the main user's own service, mirroring the Arch install on this machine:
  #   - state stays in ~/.hermes and remains self-managed (`hermes config set`, profiles, plugins),
  #     so this deliberately does NOT use upstream's services.hermes-agent (separate system user,
  #     Nix-owned config.yaml, CLI config writes blocked);
  #   - the package comes from the upstream flake (pinned in flake.nix);
  #   - gateway, Strata (local LLM) and the daedalus image endpoint run as systemd user units,
  #     started at boot through linger.
  flake.modules.nixos.hermes = moduleWithSystem ({inputs', ...}: {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.preferences.hermes;
    user = config.preferences.mainUser.username;
    # Upstream's package stamps version 0.0.0 unless told otherwise, and Hermes refuses to load any plugin
    # whose `requires_hermes` that fails (advanced-delegation needs >=0.22.5, google >=0.23.6, ...).
    # Keep this in step with the hermes-agent ref in flake.nix.
    hermes = inputs'.hermes-agent.packages.default.override {version = "1.0.4";};
    # User units start with a minimal PATH; give the agent's terminal the system and user tools.
    userPath = lib.concatStringsSep ":" [
      "%h/.local/bin"
      "/etc/profiles/per-user/${user}/bin"
      "/run/current-system/sw/bin"
      "/run/wrappers/bin"
    ];
  in {
    imports = with self.modules.nixos; [docker]; # the messenger profile uses the docker terminal sandbox

    options.preferences.hermes.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Hermes Agent user gateway plus local inference units for the main user.";
    };

    config = lib.mkIf cfg.enable {
      environment.systemPackages = [hermes];

      # Prebuilt binaries kept in $HOME (Strata engine, stable-diffusion.cpp, llama, cua-driver,
      # uv-managed Pythons) need a dynamic loader and the usual runtime libraries.
      programs.nix-ld = {
        enable = true;
        libraries = with pkgs;
          [stdenv.cc.cc.lib zlib zstd openssl curl glib libGL vulkan-loader]
          ++ lib.optional (builtins.elem "nvidia" config.services.xserver.videoDrivers) config.hardware.nvidia.package;
      };

      # Start the user units at boot, without a login (also gives cron its user bus).
      users.users.${user}.linger = true;

      systemd.user.services = {
        hermes-gateway = {
          description = "Hermes Agent Gateway";
          wantedBy = ["default.target"];
          after = ["default.target"]; # network-online.target is a system target; it has no effect here
          unitConfig.StartLimitIntervalSec = 0;
          environment = {
            HERMES_HOME = "%h/.hermes";
            HERMES_SUPERVISED_CHILD = "1";
            PATH = lib.mkForce userPath;
          };
          serviceConfig = {
            # --external-supervisor: restarts exit with 75 and systemd brings the gateway back.
            ExecStart = "${hermes}/bin/hermes gateway run --external-supervisor";
            ExecReload = "${pkgs.coreutils}/bin/kill -USR1 $MAINPID";
            ExecStop = "-${hermes}/bin/hermes --run-module gateway.systemd_stop_mark";
            ExecStopPost = "-${hermes}/bin/hermes --run-module gateway.cgroup_cleanup";
            WorkingDirectory = "%h/.hermes";
            Restart = "always";
            RestartSec = 5;
            RestartForceExitStatus = 75;
            SuccessExitStatus = 75;
            RestartPreventExitStatus = 78;
            KillMode = "mixed";
            TimeoutStopSec = 70;
            UMask = "0077";
          };
        };

        strata = {
          description = "Strata inference server (qwen4-35b-a3b-compact, 127.0.0.1:8080)";
          wantedBy = ["default.target"];
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.local/bin/strata";
          serviceConfig = {
            ExecStart = "%h/.local/bin/strata serve --profile %h/.local/state/strata/launch/compact-256k.json --host 127.0.0.1 --port 8080 --parallel 1 --shutdown-timeout 30";
            Restart = "on-failure";
            RestartSec = 30;
            TimeoutStopSec = 60;
          };
        };

        daedalus-imgproxy = {
          description = "Daedalus image endpoint (stable-diffusion.cpp FLUX.2 Klein) on 127.0.0.1:8091";
          wantedBy = ["default.target"];
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.local/share/sdcpp/imgproxy.py";
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 %h/.local/share/sdcpp/imgproxy.py";
            Restart = "on-failure";
            RestartSec = 5;
            TimeoutStopSec = 180;
          };
        };
      };

      # Webapp (9120) and webhook (8644) bind to the tailnet address only.
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [8644 9120];
    };
  });

  flake.modules.nixos.preservation = {
    config,
    lib,
    ...
  }: {
    preservation.preserveAt."/persist".users.${config.preferences.mainUser.username}.directories =
      lib.mkIf (config.preferences.hermes.enable or false) [
        ".hermes" # all agent state: config, sessions, skills, memories, profiles, models
        "agent-workspace" # Obsidian vault the agents write into
        ".local/bin" # hermes-kpxc, strata, profile wrappers
        ".local/share/strata"
        ".local/state/strata"
        ".local/share/sdcpp"
        ".local/share/hermes-kpxc"
        ".local/share/uv" # uv's Pythons (Unsloth Studio's venv; hermes-kpxc's once rebuilt on uv)
        ".config/hermes-hook" # inbox.secret: the webhook secret used by ~/.local/bin/hermes-hook
        ".cache/hermes-watch-chrome" # persistent browser profile for the eBay watch
        ".cache/huggingface"
        ".cua-driver"
        ".config/sops" # personal age key (the "old_pc" recipient in .sops.yaml)
        "Pictures/daedalus"
      ];
  };
}
