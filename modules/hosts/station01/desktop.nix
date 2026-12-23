{...}: {
  # Desktop parts the Sway setup on Arch had and the Hyprland bundle doesn't bring. The key bindings and autostart
  # that use them are in the hypr repo (modules/station.lua and modules/events.lua).
  flake.modules.nixos.station01Desktop = {pkgs, ...}: {
    environment.systemPackages = with pkgs; [
      cliphist # clipboard history, SUPER + v
      hypridle # started by Hyprland itself: graphical-session.target isn't reached without uwsm
    ];

    # Lock after 5 minutes, as swayidle did. No suspend and no screen-off: the agents and backups run all night.
    environment.etc."xdg/hypr/hypridle.conf".text = ''
      general {
        lock_cmd = hyprlock
      }

      listener {
        timeout = 300
        on-timeout = loginctl lock-session
      }
    '';

    # Without its own service hyprlock falls back to `su`'s rules for checking the password.
    security.pam.services.hyprlock = {};
  };
}
