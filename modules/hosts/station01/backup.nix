{...}: {
  # Daily restic backup of this PC to its separate drive at ~/Media, as backup-station01-arch.timer did on Arch.
  # It continues the two Arch repositories under its own host name: unchanged files take no extra space, and the
  # Arch snapshots (host station01-arch) are never pruned from here. No restic password: the drive is LUKS-encrypted.
  #   list:    restic -r ~/Media/Backups/restic/station01-arch --insecure-no-password snapshots --host station01
  #   restore: restic -r ~/Media/Backups/restic/station01-arch --insecure-no-password restore latest --host station01 --include <path> --target <dir>
  flake.modules.nixos.station01Backup = {
    config,
    lib,
    pkgs,
    ...
  }: let
    user = config.preferences.mainUser.username;
    home = "/home/${user}";
    repos = "${home}/Media/Backups/restic";

    excludes = pkgs.writeText "station01-backup-excludes" ''
      ${home}/Media
      ${home}/.cache
      ${home}/.hermes/cache
      ${home}/.local/share/Trash
      ${home}/.npm/_cacache
      ${home}/.cargo/registry
      ${home}/.go/pkg/mod
      node_modules
      ${home}/.local/share/Steam/steamapps/common
      ${home}/.local/share/Steam/steamapps/shadercache
      ${home}/.local/share/Steam/steamapps/downloading
      ${home}/.local/share/Steam/steamapps/temp
      ${home}/.config/Claude/vm_bundles
      ${home}/.config/Claude/Cache
      ${home}/.config/Claude/claude-code-vm
      ${home}/.config/chromium/*/Cache
      ${home}/.config/chromium/*/Code Cache
      ${home}/.config/chromium/*/GPUCache
      ${home}/.config/chromium/*/Service Worker/CacheStorage
      ${home}/.config/zen/**/cache2
      /persist/var/lib/docker/*
      !/persist/var/lib/docker/volumes
    '';

    job = {
      name,
      repo,
      runAs,
      paths,
    }: {
      description = "restic backup of station01 (${name}) to ~/Media";
      # Never write into the empty folder under a missing drive.
      unitConfig = {
        RequiresMountsFor = "${home}/Media";
        ConditionPathExists = "${repos}/${repo}/config";
      };
      environment = {
        RESTIC_REPOSITORY = "${repos}/${repo}";
        RESTIC_CACHE_DIR = "/var/cache/backup-station01-${name}";
      };
      path = [pkgs.restic pkgs.coreutils];
      script = ''
        rc=0
        restic --insecure-no-password backup --host station01 --tag ${name} --exclude-file ${excludes} --exclude-caches ${lib.escapeShellArgs paths} || rc=$?
        # 3 = some files changed or vanished while being read: the snapshot itself is complete
        [ "$rc" = 0 ] || [ "$rc" = 3 ] || exit "$rc"
        if [ "$(date +%u)" = 7 ]; then
          restic --insecure-no-password forget --host station01 --keep-daily 7 --keep-weekly 5 --keep-monthly 6 --prune
          restic --insecure-no-password check --read-data-subset=2%
        fi
      '';
      serviceConfig = {
        Type = "oneshot";
        User = runAs;
        CacheDirectory = "backup-station01-${name}";
        Nice = 19;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "6h";
      };
    };
    timer = at: {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = at;
        Persistent = true;
        RandomizedDelaySec = "10min";
      };
    };
  in {
    systemd.services.backup-station01-home = job {
      name = "home";
      repo = "station01-arch";
      runAs = user;
      paths = [home];
    };
    systemd.timers.backup-station01-home = timer "04:15";

    # Root-owned state that isn't in nixconf: tailnet identity, Secure Boot keys, the ~/Media key, Wi-Fi, Bluetooth.
    systemd.services.backup-station01-system = job {
      name = "system";
      repo = "station01-arch-system";
      runAs = "root";
      paths = ["/persist/etc" "/persist/var/lib" "/persist/root"];
    };
    systemd.timers.backup-station01-system = timer "05:00";
  };
}
