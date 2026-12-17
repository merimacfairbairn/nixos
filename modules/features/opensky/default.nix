{moduleWithSystem, ...}: {
  # Opensky (github.com/saadkamal/opensky): voice/text desktop control, with LOCAL models only.
  # Ported from the working Arch setup on station (see Hermes report night-2026-12-17/opensky-report.md):
  #   - vision: llama.cpp's llama-server with Qwen3-VL-2B on the CPU (127.0.0.1:8093), reached through
  #     studio-compat (127.0.0.1:8094) so Opensky uses its local "MonstarX Studio" route: point requests
  #     only draw labels, 120 s timeout, and the {answer, steps} JSON schema is enforced;
  #   - speech: whisper.cpp's whisper-server (127.0.0.1:8178), the API Opensky expects;
  #   - phone-mic: an Android phone as the microphone over adb + scrcpy, through a PipeWire null sink +
  #     remap source ("phone_mic"), created on demand by the script;
  #   - sway only: Opensky drives X11, Hyprland and GNOME. On sway it runs in its Hyprland mode through a
  #     small hyprctl shim (swaymsg-backed) and a wlrctl wrapper that scales scrolling. `opensky-local`
  #     starts everything in one command. On Hyprland (this flake's desktop) Opensky runs natively.
  # Opt-in: nothing here is enabled unless preferences.opensky.enable = true. The model servers don't start
  # at boot unless preferences.opensky.autoStart = true; `opensky-local start` (sway) or
  # `systemctl --user start opensky-vision opensky-whisper` starts them.
  flake.modules.nixos.opensky = moduleWithSystem ({...}: {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.preferences.opensky;
    user = config.preferences.mainUser.username;

    version = "0.8.0";
    # The release's Electron app (resources/app.asar, no native modules) run by nixpkgs' Electron of the
    # same major version (release: Electron 45.7.0). Not packaged: auto-updates (app.isPackaged is false).
    opensky = pkgs.stdenvNoCC.mkDerivation {
      pname = "opensky";
      inherit version;
      src = pkgs.fetchurl {
        url = "https://github.com/saadkamal/opensky/releases/download/v${version}/Opensky-${version}-linux-x64.tar.gz";
        hash = "sha256-suPIR13nTeplBakk/XnOS1nCt02oWppQSnt4x96edvk="; # b2e3c847... in the release's SHA256SUMS
      };
      nativeBuildInputs = [pkgs.makeWrapper];
      installPhase = ''
        runHook preInstall
        mkdir -p $out/share/opensky $out/bin $out/share/applications $out/share/icons/hicolor/512x512/apps
        cp -r resources/app.asar resources/app.asar.unpacked resources/assets $out/share/opensky/
        cp resources/assets/icon.png $out/share/icons/hicolor/512x512/apps/opensky.png
        # Hyprland mode (and the sway shim, which sets HYPRLAND_INSTANCE_SIGNATURE) needs the X11 backend
        # chosen on the command line: Opensky appends --ozone-platform=x11 only after Electron already
        # picked Wayland, and then no window maps (seen on sway).
        makeWrapper ${pkgs.electron_45}/bin/electron $out/bin/opensky \
          --add-flags $out/share/opensky/app.asar \
          --add-flags "\''${HYPRLAND_INSTANCE_SIGNATURE:+--ozone-platform=x11}" \
          --prefix PATH : ${lib.makeBinPath (with pkgs; [wtype wlrctl grim wl-clipboard xdotool])}
        cat > $out/share/applications/opensky.desktop <<EOF
        [Desktop Entry]
        Type=Application
        Name=Opensky
        Comment=Control the computer by voice or text (local models)
        Exec=$out/bin/opensky
        Icon=opensky
        Categories=Utility;Accessibility;
        EOF
        runHook postInstall
      '';
      meta = {
        description = "Voice and text desktop control (prebuilt app.asar on nixpkgs Electron)";
        homepage = "https://github.com/saadkamal/opensky";
        license = lib.licenses.mit;
        mainProgram = "opensky";
        platforms = ["x86_64-linux"];
      };
    };

    # Helpers in one store dir, laid out the way the scripts expect (OPENSKY_HOME / OPENSKY_TOOLS):
    #   shim/  hyprctl (sway shim), wlrctl (scroll-scaling wrapper): only on Opensky's own PATH, never
    #          globally, so they can't shadow a real Hyprland's hyprctl;
    #   bin/   adb, scrcpy, wlrctl, wtype for phone-mic and the app.
    openskyHome = pkgs.runCommand "opensky-local-home" {nativeBuildInputs = [pkgs.python3];} ''
      mkdir -p $out/shim $out/bin $out/bin-scripts
      install -m755 ${./hyprctl-sway-shim.py} $out/shim/hyprctl
      install -m755 ${./wlrctl-sway-scroll.sh} $out/shim/wlrctl
      substituteInPlace $out/shim/wlrctl \
        --replace-fail '$HOME/.hermes/tools/opensky/bin/wlrctl' '${pkgs.wlrctl}/bin/wlrctl'
      patchShebangs $out/shim
      for b in ${pkgs.android-tools}/bin/adb ${pkgs.scrcpy}/bin/scrcpy ${pkgs.wlrctl}/bin/wlrctl ${pkgs.wtype}/bin/wtype; do
        ln -s $b $out/bin/
      done
      ln -s ${phone-mic}/bin/phone-mic $out/bin-scripts/phone-mic
    '';

    scriptPath = with pkgs; [coreutils gnugrep gnused gawk util-linux procps curl python3 pulseaudio pipewire systemd];

    phone-mic = pkgs.writeShellApplication {
      name = "phone-mic";
      runtimeInputs = scriptPath ++ [pkgs.android-tools pkgs.scrcpy];
      runtimeEnv = {
        SCRCPY = "${pkgs.scrcpy}/bin/scrcpy";
        ADB = "${pkgs.android-tools}/bin/adb";
        OPENSKY_WHISPER_PORT = toString cfg.whisper.port;
      };
      checkPhase = ""; # tested as-is on the Arch install; keep the file identical
      text = builtins.readFile ./phone-mic.sh;
    };

    opensky-local = pkgs.writeShellApplication {
      name = "opensky-local";
      runtimeInputs = scriptPath ++ [pkgs.sway phone-mic];
      runtimeEnv = {
        OPENSKY_HOME = "${openskyHome}";
        OPENSKY_APP = "${opensky}/bin/opensky";
        PHONE_MIC = "${phone-mic}/bin/phone-mic";
        ADB = "${pkgs.android-tools}/bin/adb";
        VISION_PORT = toString cfg.vision.port;
        STUDIO_SHIM_PORT = toString cfg.vision.studioPort;
        WHISPER_PORT = toString cfg.whisper.port;
        VISION_ALIAS = cfg.vision.alias;
      };
      checkPhase = "";
      text = builtins.readFile ./opensky-local.sh;
    };

    userPath = lib.mkForce (lib.concatStringsSep ":" [
      "%h/.local/bin"
      "/etc/profiles/per-user/${user}/bin"
      "/run/current-system/sw/bin"
      "/run/wrappers/bin"
    ]);
    boot = lib.optional cfg.autoStart "default.target";
  in {
    options.preferences.opensky = {
      enable = lib.mkEnableOption "Opensky desktop control with local vision/speech servers and the phone microphone";
      autoStart = lib.mkEnableOption "starting the local vision and whisper servers at boot (otherwise on demand)";
      sway.enable = lib.mkEnableOption "the sway support: `opensky-local` plus the hyprctl shim and wlrctl wrapper it puts on Opensky's PATH";
      vision = {
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.llama-cpp;
          defaultText = lib.literalExpression "pkgs.llama-cpp";
          description = "llama.cpp providing llama-server. For the GPU use pkgs.llama-cpp.override { cudaSupport = true; } and set vision.gpuLayers.";
        };
        model = lib.mkOption {
          type = lib.types.str;
          default = "%h/.hermes/models/qwen3-vl-2b/Qwen3VL-2B-Instruct-Q4_K_M.gguf";
          description = "GGUF vision model (systemd specifiers allowed). Qwen3-VL-2B was the fastest model that pointed correctly in Opensky's own test.";
        };
        mmproj = lib.mkOption {
          type = lib.types.str;
          default = "%h/.hermes/models/qwen3-vl-2b/mmproj-Qwen3VL-2B-Instruct-Q8_0.gguf";
          description = "Matching multimodal projector.";
        };
        alias = lib.mkOption {
          type = lib.types.str;
          default = "qwen3-vl-2b";
          description = "Model name served to Opensky.";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 8093;
          description = "llama-server port (avoids Strata 8080, daedalus 8091).";
        };
        studioPort = lib.mkOption {
          type = lib.types.port;
          default = 8094;
          description = "studio-compat proxy port; Opensky reads it from OPENSKY_STUDIO_PORT.";
        };
        threads = lib.mkOption {
          type = lib.types.int;
          default = 3;
          description = "Generation threads (CPU).";
        };
        batchThreads = lib.mkOption {
          type = lib.types.int;
          default = 6;
          description = "Prompt/image threads; short bursts on all 6 cores of the i5-9400F (the unit runs at Nice 5).";
        };
        imageMaxTokens = lib.mkOption {
          type = lib.types.nullOr lib.types.int;
          default = 512;
          description = ''
            Cap on screenshot tokens. Measured on the CPU: default (~1100) 44-80 s per new screen, over Opensky's
            limits; 512 = 17 s with correct points; 384 = 12 s; 256 = 7 s (less precise on small icons).
            Set null when the model runs on a GPU.
          '';
        };
        gpuLayers = lib.mkOption {
          type = lib.types.int;
          default = 0;
          description = "Layers offloaded to the GPU (99 = all). 0 keeps it on the CPU and hides the GPU from it.";
        };
      };
      whisper = {
        model = lib.mkOption {
          type = lib.types.str;
          default = "%h/.hermes/models/whisper/ggml-base.en.bin";
          description = "whisper.cpp ggml model. ggml-small.en.bin recognises short commands better and is slower.";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 8178;
          description = "whisper-server port (Opensky's default; OPENSKY_WHISPER_PORT overrides it).";
        };
        threads = lib.mkOption {
          type = lib.types.int;
          default = 4;
          description = "whisper.cpp threads.";
        };
      };
    };

    config = lib.mkIf cfg.enable {
      environment.systemPackages =
        [opensky phone-mic]
        ++ (with pkgs; [wtype wlrctl grim wl-clipboard scrcpy android-tools whisper-cpp cfg.vision.package])
        ++ lib.optional cfg.sway.enable opensky-local;

      # Opensky's local Studio route points at studio-compat (Hyprland launches read this too).
      environment.sessionVariables = {
        OPENSKY_STUDIO_PORT = toString cfg.vision.studioPort;
        OPENSKY_WHISPER_PORT = toString cfg.whisper.port;
      };

      # adb: no programs.adb / adbusers group any more; systemd >= 258 grants the logged-in seat user
      # access to Android devices (uaccess). android-tools above provides adb.
      users.users.${user}.linger = lib.mkIf cfg.autoStart true; # start the servers at boot without a login

      # phone-mic needs PipeWire's PulseAudio server (pactl load-module, paplay); the audio bundle has it.
      assertions = [
        {
          assertion = config.services.pipewire.pulse.enable;
          message = "preferences.opensky needs services.pipewire.pulse.enable (phone-mic uses pactl modules).";
        }
      ];

      systemd.user.services = {
        opensky-vision = {
          description = "Opensky local vision model (llama-server, ${cfg.vision.alias}) on 127.0.0.1:${toString cfg.vision.port}";
          wantedBy = boot;
          after = ["default.target"];
          wants = ["opensky-studio-shim.service"];
          environment =
            {PATH = userPath;}
            // lib.optionalAttrs (cfg.vision.gpuLayers == 0) {CUDA_VISIBLE_DEVICES = "";};
          unitConfig.ConditionPathExists = [cfg.vision.model cfg.vision.mmproj];
          serviceConfig = {
            ExecStart = lib.concatStringsSep " " ([
                "${cfg.vision.package}/bin/llama-server --host 127.0.0.1 --port ${toString cfg.vision.port}"
                "-m ${cfg.vision.model} --mmproj ${cfg.vision.mmproj} --alias ${cfg.vision.alias}"
                "-ngl ${toString cfg.vision.gpuLayers} -t ${toString cfg.vision.threads} -tb ${toString cfg.vision.batchThreads}"
                "-c 16384 --parallel 1 --jinja --no-webui --cache-ram 0"
              ]
              ++ lib.optional (cfg.vision.imageMaxTokens != null) "--image-max-tokens ${toString cfg.vision.imageMaxTokens}");
            Restart = "on-failure";
            RestartSec = 5;
            Nice = 5; # below Strata and interactive work
          };
        };

        opensky-studio-shim = {
          description = "Opensky studio-compat proxy 127.0.0.1:${toString cfg.vision.studioPort} -> llama-server :${toString cfg.vision.port}";
          after = ["opensky-vision.service"];
          partOf = ["opensky-vision.service"];
          environment = {
            STUDIO_SHIM_PORT = toString cfg.vision.studioPort;
            VISION_PORT = toString cfg.vision.port;
            STUDIO_SHIM_SCHEMA = "${./opensky-local-format.json}";
          };
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 -I ${./studio-compat.py}";
            Restart = "on-failure";
            RestartSec = 3;
          };
        };

        opensky-whisper = {
          description = "Opensky local speech-to-text (whisper.cpp server) on 127.0.0.1:${toString cfg.whisper.port}";
          wantedBy = boot;
          after = ["default.target"];
          environment.PATH = userPath;
          unitConfig.ConditionPathExists = cfg.whisper.model;
          serviceConfig = {
            ExecStart = "${pkgs.whisper-cpp}/bin/whisper-server --host 127.0.0.1 --port ${toString cfg.whisper.port} -m ${cfg.whisper.model} -t ${toString cfg.whisper.threads} -l en -nt";
            Restart = "on-failure";
            RestartSec = 5;
          };
        };
      };

    };
  });

  flake.modules.nixos.preservation = {
    config,
    lib,
    ...
  }: {
    preservation.preserveAt."/persist".users.${config.preferences.mainUser.username}.directories =
      lib.mkIf (config.preferences.opensky.enable or false) (
        [
          ".config/Opensky" # preferences.json: provider, model, language, approval mode, auto-listen
          ".config/opensky-local" # optional env overrides for opensky-local (ports, OPENSKY_SWAY_OUTPUT, PHONE_MIC_TCPIP)
          ".android" # adbkey: the key the phone authorised for USB/wireless debugging
        ]
        # The models live in ~/.hermes/models, which the hermes module already preserves.
        ++ lib.optional (!(config.preferences.hermes.enable or false)) ".hermes/models"
      );
  };
}
