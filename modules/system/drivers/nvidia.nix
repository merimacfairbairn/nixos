{
  flake.modules.nixos.nvidiaDrivers = {config, ...}: {
    hardware.graphics = {
      enable = true;
      enable32Bit = true;
    };

    services.xserver.videoDrivers = ["nvidia"];

    hardware.nvidia = {
      modesetting.enable = true;
      open = true; # RTX 20xx (Turing) and newer support the open kernel modules
      nvidiaSettings = true;
      # Must match the running kernel (station01 runs zen), so derive it from boot.kernelPackages.
      package = config.boot.kernelPackages.nvidiaPackages.stable;
    };
  };
}
