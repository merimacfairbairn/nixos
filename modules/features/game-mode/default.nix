{self, ...}: {
  # Game mode: while a game runs, the local AI servers are stopped (both GPUs' memory and about 27 GB of RAM come
  # free) and the agents' background work gets a small share of the CPU. Afterwards everything that ran is started again.
  #
  # Feral GameMode decides whether a game is running. It is told by
  #   - game-mode-watch, which sees every game Steam starts (native and Proton), so no launch options are needed
  #   - `gamemoderun <command>` for games outside Steam
  #   - `game-mode on|off|toggle` by hand
  # The bots keep answering meanwhile: with Strata down they use their fallback model (hermes fallback list).
  flake.modules.nixos.gameMode = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.preferences.gameMode;
    user = config.preferences.mainUser.username;

    game-mode = pkgs.writeShellApplication {
      name = "game-mode";
      runtimeInputs = with pkgs; [systemd procps coreutils libnotify config.programs.gamemode.package];
      text = ''
        dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/game-mode"
        ai=(${lib.escapeShellArgs cfg.stopUnits})
        quiet=(${lib.escapeShellArgs cfg.throttleUnits})
        sc() { systemctl --user "$@"; }
        tell() { notify-send --app-name "Game mode" "$@" 2>/dev/null || true; }
        gaming() { gamemoded -s 2>/dev/null | grep -q "is active"; }

        case "''${1:-status}" in
          on) sc start game-mode-manual.service ;;
          off) sc stop game-mode-manual.service ;;
          toggle) if sc -q is-active game-mode-manual.service; then sc stop game-mode-manual.service; else sc start game-mode-manual.service; fi ;;
          status)
            if [ -e "$dir/active" ]; then echo "on"; else echo "off"; fi
            for u in "''${ai[@]}"; do printf '  %-20s %s\n' "$u" "$(sc is-active "$u" || true)"; done
            ;;

          # ---- called by game-mode.service ----
          enter)
            mkdir -p "$dir"
            : > "$dir/resume"
            for u in "''${ai[@]}"; do
              case "$(sc is-active "$u" || true)" in active | activating | reloading) echo "$u" >> "$dir/resume" ;; esac
            done
            touch "$dir/active" # from here on these units refuse to start (ConditionPathExists below)
            # In the listed order, one by one: the image server restarts Strata when it stops in the middle of a picture.
            for u in "''${ai[@]}"; do sc stop "$u" || true; done
            for u in "''${quiet[@]}"; do sc set-property --runtime "$u" CPUWeight=20 IOWeight=20 || true; done
            ${lib.optionalString cfg.liftGpuCap "systemctl start gpu-full-power.service || true"}
            tell "Game mode on" "Local AI is stopped until you finish playing."
            ;;
          leave)
            rm -f "$dir/active"
            ${lib.optionalString cfg.liftGpuCap "systemctl stop gpu-full-power.service || true"}
            for u in "''${quiet[@]}"; do sc set-property --runtime "$u" CPUWeight=100 IOWeight=100 || true; done
            if [ -s "$dir/resume" ]; then xargs -a "$dir/resume" systemctl --user --no-block start; fi
            tell "Game mode off" "Local AI is starting again."
            ;;

          # ---- game-mode-watch.service ----
          watch)
            idle=0
            while true; do
              # Steam runs every game as: reaper SteamLaunch AppId=<id> -- <command>. GameMode drops it when it exits.
              for pid in $(pgrep -f '/reaper SteamLaunch AppId=' || true); do
                gamemoded -s"$pid" 2>/dev/null | grep -q "is active and" || gamemoded -r"$pid" > /dev/null 2>&1 || true
              done
              # Put things right if GameMode went away without running its end script.
              if [ -e "$dir/active" ] && ! gaming; then idle=$((idle + 1)); else idle=0; fi
              if [ "$idle" -ge 3 ]; then sc stop game-mode.service || true; idle=0; fi
              sleep 5
            done
            ;;
          *) echo "usage: game-mode [status|on|off|toggle]" >&2; exit 2 ;;
        esac
      '';
    };
    exe = lib.getExe game-mode;
  in {
    options.preferences.gameMode = {
      stopUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["daedalus-imgproxy.service" "strata.service" "llama-fim.service"];
        description = "User units stopped while a game runs, in this order, and started again afterwards.";
      };
      throttleUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["hermes-gateway.service" "hermes-bot-screen.service"];
        description = "User units that keep running with a fifth of the normal CPU and disk weight.";
      };
      liftGpuCap = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Lift the 140 W / 1500 MHz cap of gpu-power-cap.service while a game runs. Only with a PSU that can take it.";
      };
    };

    config = {
      programs.gamemode = {
        enable = true;
        settings = {
          general = {
            renice = 10;
            inhibit_screensaver = 1; # playing with a controller must not lock the screen
          };
          # GameMode kills these scripts after 10 s and stopping Strata can take longer, so only trigger the unit.
          custom = {
            start = "${pkgs.systemd}/bin/systemctl --user --no-block start game-mode.service";
            end = "${pkgs.systemd}/bin/systemctl --user --no-block stop game-mode.service";
          };
        };
      };
      users.users.${user}.extraGroups = ["gamemode"]; # CPU governor and priorities
      environment.systemPackages = [game-mode];

      systemd.user.services =
        {
          game-mode = {
            description = "Game mode: local AI servers stopped, agents throttled";
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${exe} enter";
              ExecStop = "${exe} leave";
              TimeoutStartSec = 300;
            };
          };
          game-mode-manual = {
            description = "Game mode switched on by hand";
            serviceConfig.ExecStart = "${config.programs.gamemode.package}/bin/gamemoded -r";
          };
          game-mode-watch = {
            description = "Tells GameMode about games started by Steam";
            wantedBy = ["default.target"];
            serviceConfig = {
              ExecStart = "${exe} watch";
              Restart = "always";
              RestartSec = 10;
            };
          };
        }
        # Nothing (an agent, a cron job, the image server) can bring them back in the middle of a game.
        // lib.genAttrs (map (lib.removeSuffix ".service") cfg.stopUnits) (_: {
          unitConfig.ConditionPathExists = ["!%t/game-mode/active"];
        });

      systemd.services.gpu-full-power = lib.mkIf cfg.liftGpuCap {
        description = "Default GPU power limit and clocks while a game runs";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "gpu-full-power" ''
            smi=${lib.getBin config.hardware.nvidia.package}/bin/nvidia-smi
            $smi -rgc
            $smi --query-gpu=index,power.default_limit --format=csv,noheader,nounits | while IFS=', ' read -r i w; do $smi -i "$i" -pl "$w"; done
          '';
          ExecStop = "${pkgs.systemd}/bin/systemctl restart gpu-power-cap.service";
        };
      };
      security.polkit.extraConfig = lib.mkIf cfg.liftGpuCap ''
        polkit.addRule(function (action, subject) {
          if (action.id == "org.freedesktop.systemd1.manage-units" && action.lookup("unit") == "gpu-full-power.service" && subject.user == "${user}")
            return polkit.Result.YES;
        });
      '';
    };
  };

  # nix build .#checks.x86_64-linux.game-mode   (boots a small VM; needs /dev/kvm)
  perSystem = {pkgs, ...}: {
    checks.game-mode = pkgs.testers.runNixOSTest (import ./_test.nix {inherit self;});
  };
}
