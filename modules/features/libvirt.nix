{
  flake.modules.nixos.libvirt = {
    virtualisation.libvirtd = {
      enable = true;
      qemu.runAsRoot = true;
    };
    programs.virt-manager.enable = true;
  };

  flake.modules.nixos.preservation = {
    config,
    lib,
    ...
  }: {
    preservation.preserveAt."/persist".directories = lib.mkIf config.virtualisation.libvirtd.enable [
      "/var/lib/libvirt"
    ];
  };
}
