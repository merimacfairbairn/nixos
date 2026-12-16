{
  self,
  inputs,
  ...
}: {
  flake.nixosConfigurations.mobile01 = inputs.nixpkgs.lib.nixosSystem {
    modules = with self.modules.nixos; [
      mobile01Config
      desktop
      development
      upower
      sddm-autologin

      diskoTmpfsRoot # its preservation module comes with the desktop bundle
      securebootTPM
    ];
  };

  flake.modules.nixos.mobile01Config = {...}: {
    networking = {
      hostName = "mobile01";
    };

    imports = [
      ./_hardware-configuration.nix
    ];
  };
}
