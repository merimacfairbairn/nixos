{inputs, ...}: {
  flake.modules.nixos.securebootTPM = {
    config,
    lib,
    pkgs,
    ...
  }: let
    # PCRs the LUKS key is sealed to: 0 = firmware code, 7 = Secure Boot state and keys. Rebuilding
    # NixOS changes neither. Never add 9 (initrd + kernel command line, whose
    # init=/nix/store/...-nixos-system-<host>-.../init is unique to every generation) or 4/11 (the boot
    # loader and the per-generation boot images): TPM unlock would then fail after every rebuild.
    # With Secure Boot off this protects the data if the disk is taken out, not if the whole machine
    # is taken. With Secure Boot on (lanzaboote's keys enrolled) PCR 7 also pins those keys, so only
    # boots they signed unlock. Enabling Secure Boot changes PCR 7: run `sudo tpm-enroll` once after.
    tpmPcrs = "0+7";
    tpmDevices =
      lib.mapAttrsToList (_: dev: dev.device)
      (lib.filterAttrs (_: dev: lib.elem "tpm2-device=auto" dev.crypttabExtraOpts) config.boot.initrd.luks.devices);
    tpmEnroll = pkgs.writeShellApplication {
      name = "tpm-enroll";
      runtimeInputs = [config.systemd.package pkgs.cryptsetup];
      text = ''
        # Seal each TPM-unlocked LUKS volume's key to PCRs ${tpmPcrs}, then test-unlock it with the TPM.
        # Asks for the volume's passphrase; the passphrase slot stays, only the TPM slot is replaced.
        # `tpm-enroll --check` only runs the test unlock.
        [ "$(id -u)" -eq 0 ] || { echo "Run it with sudo."; exit 1; }
        devices=(${lib.escapeShellArgs tpmDevices})
        [ "''${#devices[@]}" -gt 0 ] || { echo "No TPM-unlocked LUKS volumes on this host."; exit 0; }
        for dev in "''${devices[@]}"; do
          if [ "''${1:-}" != "--check" ]; then
            echo "== $dev: sealing its key to the TPM with PCRs ${tpmPcrs}. Enter its passphrase when asked."
            systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=${tpmPcrs} "$dev"
          fi
          # NixOS's cryptsetup ignores --external-tokens-path and loads token plugins by bare file
          # name, so systemd's plugin directory goes on the loader path for the test unlock.
          if LD_LIBRARY_PATH=${config.systemd.package}/lib/cryptsetup \
            cryptsetup open --test-passphrase --token-only --token-type systemd-tpm2 "$dev"; then
            echo "OK: $dev unlocks with the TPM."
          else
            echo "WARNING: the TPM test unlock of $dev failed; its passphrase still works."
          fi
        done
      '';
    };
  in {
    imports = [inputs.lanzaboote.nixosModules.lanzaboote];

    environment.systemPackages = [pkgs.sbctl tpmEnroll];

    boot.loader.systemd-boot.enable = lib.mkForce false;
    boot.loader.efi.canTouchEfiVariables = true;

    boot.lanzaboote = {
      enable = true;
      pkiBundle = "/var/lib/sbctl";

      autoGenerateKeys.enable = true;
      autoEnrollKeys = {
        enable = true;
        includeMicrosoftKeys = true;
      };
    };
  };

  flake.modules.nixos.preservation = {
    lib,
    config,
    ...
  }: let
    cfgLzb = config.boot.lanzaboote;
  in {
    preservation.preserveAt."/persist" = {
      files = lib.mkIf cfgLzb.autoEnrollKeys.enable [
        "/var/lib/auto-cryptenroll"
      ];
      directories = lib.mkIf cfgLzb.enable [
        "/var/lib/sbctl"
      ];
    };
  };
}
