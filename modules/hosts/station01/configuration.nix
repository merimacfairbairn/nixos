{
  self,
  inputs,
  ...
}: {
  flake.nixosConfigurations.station01 = inputs.nixpkgs.lib.nixosSystem {
    modules = with self.modules.nixos; [
      station01Config
      station01State
      station01Apps
      station01Desktop
      station01Backup
      desktop
      development
      steam
      gameMode
      nvidiaDrivers
      hermes

      diskoTmpfsRoot # its preservation module comes with the desktop bundle
      securebootTPM
    ];
  };

  flake.modules.nixos.station01Config = {pkgs, ...}: {
    networking = {
      hostName = "station01";
    };

    boot.kernelPackages = pkgs.linuxPackages_zen;

    # Same user name as on the Arch install, so the absolute /home/aboba paths in ~/.hermes
    # (profile configs, docker mounts, launch files, venvs) keep working after the migration.
    preferences.mainUser.username = "aboba";

    disko.diskDevice = "/dev/disk/by-id/nvme-WD_Blue_SN570_1TB_22404S801452";

    imports = [
      ./_hardware-configuration.nix
    ];
  };
}
