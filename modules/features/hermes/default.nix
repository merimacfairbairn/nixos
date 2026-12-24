{
  self,
  inputs,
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
  flake.modules.nixos.hermes = moduleWithSystem ({
    inputs',
    system,
    ...
  }: {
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
    # The Nix package's Python environment is fixed at build time, and Hermes refuses a plugin whose Python
    # requirement is missing from it. So what `hermes pm install` added on Arch has to be named here:
    #   piper      the local voice (CLI and Housemate)
    #   honcho-ai  the honcho plugin, the agents' shared memory on server01
    # Its other requirements (httpx, pydantic, certifi) already ship with Hermes; adding them again would collide.
    hermesPython = inputs.hermes-agent.inputs.nixpkgs.legacyPackages.${system}.python314Packages;
    honcho-ai = hermesPython.buildPythonPackage {
      pname = "honcho-ai";
      version = "2.11.0"; # the version on the Arch install
      format = "wheel";
      src = pkgs.fetchurl {
        url = "https://files.pythonhosted.org/packages/d6/16/c88f61502e5b8478606976592911e2e87ef16688519dc4be1d3d2ad05081/honcho_ai-2.11.0-py3-none-any.whl";
        hash = "sha256-TyjBzz8ej5EZ5guim1Ybj0H1jkjJapVtJdJvudAZnw4=";
      };
      dontCheckRuntimeDeps = true;
      doCheck = false;
    };
    hermes = inputs'.hermes-agent.packages.default.override {
      version = "1.0.8";
      extraDependencyGroups = ["piper"];
      extraPythonPackages = [honcho-ai];
    };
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
      environment.systemPackages =
        [
          hermes
          hermes.hermesDesktop # Hermes Desktop (on Arch: the build inside ~/.hermes/hermes-agent)
        ]
        # What `hermes computer-use screen start` runs (the agents' own virtual screen): TigerVNC's Xvnc
        # plus a minimal XFCE session (bots/desktop/runtime.py REQUIRED_BINARIES).
        ++ (with pkgs; [tigervnc xfwm4 xfce4-panel xfdesktop xfce4-settings xfce4-terminal dbus xauth xdpyinfo xprop xsetroot xset setxkbmap]);

      # Prebuilt binaries kept in $HOME (Strata engine, stable-diffusion.cpp, llama, cua-driver,
      # uv-managed Pythons) need a dynamic loader and the usual runtime libraries.
      programs.nix-ld = {
        enable = true;
        libraries = with pkgs;
          [stdenv.cc.cc.lib zlib zstd openssl curl glib libGL vulkan-loader]
          # What Hermes' own downloads in ~/.hermes/tools link against: its Chromium (browser tool) and cua-driver
          # (computer use). `hermes doctor` says they are fine even when they can't start.
          ++ [nspr nss at-spi2-core cairo cups dbus expat libgbm pango systemdLibs alsa-lib]
          ++ [libx11 libxcb libxcomposite libxdamage libxext libxfixes libxi libxkbcommon libxrandr libxtst]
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
            # The Webapp (webapp.host) binds the tailnet address, which tailscaled assigns up to a minute after
            # boot, and the gateway only waits 20 s for it. Wait up to 120 s for a 100.x address on tailscale0,
            # then start regardless so Telegram still comes up (the Arch install's wait-tailscale.conf drop-in).
            ExecStartPre = "${pkgs.writeShellScript "hermes-wait-tailscale" ''
              for _ in $(${pkgs.coreutils}/bin/seq 120); do
                ${pkgs.iproute2}/bin/ip -4 -o addr show dev tailscale0 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q 'inet 100\.' && exit 0
                ${pkgs.coreutils}/bin/sleep 1
              done
              echo "tailscale address not up after 120s; starting anyway"
            ''}";
            TimeoutStartSec = 180;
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
          # Split over both cards (RTX 3060 12 GB + RTX 2060 SUPER 8 GB), as on Arch since 2026-12-19.
          description = "Strata inference server (Qwen4-35B-A3B Balanced v3, RTX 3060 + 2060 SUPER, 127.0.0.1:8080)";
          wantedBy = ["default.target"];
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.local/bin/strata";
          serviceConfig = {
            ExecStart = "%h/.local/bin/strata serve --profile %h/.local/state/strata/launch/balanced-256k.json --host 127.0.0.1 --port 8080 --parallel 1 --shutdown-timeout 30";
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

        # The default (CLI) agent's own virtual screen (Xvnc + XFCE), never the real desktop.
        hermes-bot-screen = {
          description = "Virtual screen for the Hermes default (CLI) agent: its own Xvnc display";
          wantedBy = ["default.target"];
          # default.target too: a unit default.target wants gets an implicit Before=default.target unless it is
          # ordered after it. The gateway is (After=default.target), so without this the chain
          # default.target -> bot-screen -> gateway -> default.target is a cycle, and systemd drops this
          # unit's start job at boot (seen in the 2026-12-23 VM rehearsal: the bot screen never came up).
          after = ["default.target" "hermes-gateway.service"];
          environment.PATH = lib.mkForce userPath;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # After a power cut Hermes refuses the agent's signed-in browser profile until its old lock is gone.
            ExecStartPre = "-${pkgs.python3}/bin/python3 %h/.hermes/scripts-local/clear-stale-browser-locks.py";
            ExecStart = "${hermes}/bin/hermes computer-use screen start";
            ExecStop = "${hermes}/bin/hermes computer-use screen stop --force";
            TimeoutStartSec = 120;
          };
        };

        # Hermes 1.0.4 copies the virtual screen's published env, XDG_* dirs included, into every terminal
        # command while the screen runs, so nix, gh and sops miss ~/.config. Strip those lines from it
        # (started by hermes-bot-screen-env.path; the screen's own processes keep their XDG dirs).
        hermes-bot-screen-env = {
          description = "Keep the Bot Desktop's XDG dirs out of the agent's terminal commands";
          serviceConfig = {
            Type = "oneshot";
            # grep first: sed -i rewrites the file even without a match, which would re-trigger the .path unit.
            ExecStart = "${pkgs.writeShellScript "hermes-bot-screen-env" ''
              f="$HOME/.hermes/bot-desktop/env"
              if ${pkgs.gnugrep}/bin/grep -q '^XDG_' "$f" 2>/dev/null; then ${pkgs.gnused}/bin/sed -i '/^XDG_/d' "$f"; fi
            ''}";
          };
        };

        # Loop doctor (loop-rescue plugin in ~/.hermes/plugins): Claude Opus fixes the causes of local-model
        # loops in skills, prompts and scripts, commits them to ~/.hermes/agent-history, and reports on Telegram.
        hermes-loop-doctor = {
          description = "Hermes loop doctor: Claude Opus fixes the causes of local-model loops";
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.hermes/plugins/loop-rescue/doctor.py";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.python3}/bin/python3 %h/.hermes/plugins/loop-rescue/doctor.py";
            TimeoutStartSec = "80min";
            Nice = 5;
          };
        };

        # Watchdog profile: health checks every 30 min, security checks every 6 h, alerts through the watchdog
        # Telegram bot (~/.hermes/profiles/watchdog/scripts/watchdog.py, stdlib only).
        hermes-watchdog-health = {
          description = "Hermes Watchdog: health checks (alerts via the watchdog Telegram bot)";
          onFailure = ["hermes-watchdog-failed@%n.service"];
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.hermes/profiles/watchdog/scripts/watchdog.py";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.python3}/bin/python3 %h/.hermes/profiles/watchdog/scripts/watchdog.py health";
            TimeoutStartSec = "15min";
            Nice = 10;
          };
        };
        hermes-watchdog-security = {
          description = "Hermes Watchdog: security checks (alerts via the watchdog Telegram bot)";
          onFailure = ["hermes-watchdog-failed@%n.service"];
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.hermes/profiles/watchdog/scripts/watchdog.py";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.python3}/bin/python3 %h/.hermes/profiles/watchdog/scripts/watchdog.py security";
            TimeoutStartSec = "15min";
            Nice = 10;
          };
        };
        # Tells the user that a watchdog check itself failed: watchdog bot first, messenger bot as a fallback.
        "hermes-watchdog-failed@" = {
          description = "Tell the user on Telegram that the Hermes Watchdog unit %i failed";
          environment.PATH = lib.mkForce userPath;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.writeShellScript "hermes-watchdog-failed" ''
              msg="Watchdog: the check $1 itself failed. Details: journalctl --user -u $1"
              ${hermes}/bin/hermes -p watchdog send -q -t telegram:1062278422 "$msg" ||
                ${hermes}/bin/hermes -p messenger send -q -t telegram:1062278422 "$msg"
            ''} %i";
          };
        };

        # llama.cpp FIM server for Neovim ghost text (llama.vim) on 127.0.0.1:8012. Prebuilt llama-server
        # binaries in ~/.local/share/llama.cpp (nix-ld), settings in ~/.config/llama-fim/llama-fim.env.
        llama-fim = {
          description = "llama.cpp FIM server for Neovim ghost text (llama.vim), 127.0.0.1:8012";
          wantedBy = ["default.target"];
          environment.PATH = lib.mkForce userPath;
          unitConfig.ConditionPathExists = "%h/.config/llama-fim/run-llama-fim.sh";
          serviceConfig = {
            Type = "exec";
            EnvironmentFile = "%h/.config/llama-fim/llama-fim.env";
            ExecStart = "${pkgs.bash}/bin/bash %h/.config/llama-fim/run-llama-fim.sh";
            Nice = 10;
            IOSchedulingClass = "idle";
            MemoryMax = "4G";
            Restart = "on-failure";
            RestartSec = 15;
          };
        };
      };

      systemd.user.paths.hermes-bot-screen-env = {
        wantedBy = ["default.target"];
        pathConfig.PathChanged = "%h/.hermes/bot-desktop/env";
      };

      systemd.user.timers.hermes-loop-doctor = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "10min";
          OnUnitInactiveSec = "15min"; # 15 minutes after each run ends
          RandomizedDelaySec = 60;
        };
      };
      systemd.user.timers.hermes-watchdog-health = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "5min";
          OnUnitActiveSec = "30min";
          Persistent = true;
        };
      };
      systemd.user.timers.hermes-watchdog-security = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "15min";
          OnUnitActiveSec = "6h";
          RandomizedDelaySec = "10min";
          Persistent = true;
        };
      };

      # Webapp (9120) and webhook (8644) bind to the tailnet address only.
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [8644 9120];
      # Housemate, the room speakers (the old Pixel 7a): LAN only, as in the Arch install's ufw rule.
      networking.firewall.interfaces.eno1.allowedTCPPorts = [8742];
    };
  });

  flake.modules.nixos.preservation = {
    config,
    lib,
    ...
  }: {
    preservation.preserveAt."/persist".users.${config.preferences.mainUser.username}.directories =
      lib.mkIf (config.preferences.hermes.enable or false) [
        {
          directory = ".hermes"; # all agent state: config, sessions, skills, memories, profiles, models, plugins, cron, kanban and the Obsidian vault (.hermes/brain)
          mode = "0700"; # as on Arch: .env, auth.json and the profiles' bot tokens live here
        }
        ".local/bin" # hermes-kpxc, strata, profile wrappers
        ".local/share/strata"
        ".local/state/strata"
        ".config/strata" # Strata's settings, model profiles and launch presets
        ".local/share/sdcpp"
        ".local/share/hermes-kpxc"
        ".config/hermes-kpxc" # association.json: hermes-kpxc's KeePassXC association (without it KeePassXC must re-approve)
        ".local/share/llama.cpp" # prebuilt llama-server builds that llama-fim runs
        ".config/llama-fim" # llama-fim's launcher and settings
        ".local/share/uv" # uv's Pythons behind the hermes-kpxc, kdbx-drive-backup and Unsloth venvs
        ".config/hermes-hook" # inbox.secret: the webhook secret used by ~/.local/bin/hermes-hook
        ".cache/hermes-watch-chrome" # persistent browser profile for the eBay watch
        ".cache/huggingface"
        ".cua-driver"
        ".config/sops" # personal age key (the "old_pc" recipient in .sops.yaml)
        "Pictures/daedalus"
      ];
  };
}
