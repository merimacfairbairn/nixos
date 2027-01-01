{...}: {
  # Tailnet door to Strata for server01's Honcho, and nobody else: 100.79.145.12:8081 -> 127.0.0.1:8080.
  # server01's haproxy checks it every 10 s and uses its own small model while this PC is off or in game mode.
  # On Arch this was ~/.config/systemd/user/honcho-strata-proxy.service. Off again: `systemctl --user stop honcho-strata-proxy`.
  flake.modules.nixos.station01State = {pkgs, ...}: let
    pc = "100.79.145.12"; # this PC on the tailnet (also `pcStrata` in modules/containers/honcho)
    server01 = "100.78.78.7";
  in {
    systemd.user.services.honcho-strata-proxy = {
      description = "Tailnet door to Strata for server01's Honcho only (${pc}:8081 -> 127.0.0.1:8080)";
      wantedBy = ["default.target"];
      unitConfig.ConditionPathExists = "%h/.hermes/scripts-local/honcho-strata-proxy.py";
      serviceConfig = {
        # Wait for the tailnet address; systemd retries until it is there.
        ExecStartPre = "${pkgs.bash}/bin/sh -c '${pkgs.iproute2}/bin/ip -4 addr show tailscale0 | ${pkgs.gnugrep}/bin/grep -q \"inet ${pc}/\"'";
        ExecStart = "${pkgs.python3}/bin/python3 %h/.hermes/scripts-local/honcho-strata-proxy.py --listen ${pc}:8081 --to 127.0.0.1:8080 --allow ${server01}";
        Restart = "always";
        RestartSec = 30;
        MemoryMax = "128M";
        NoNewPrivileges = true;
      };
    };
    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [8081];
  };
}
