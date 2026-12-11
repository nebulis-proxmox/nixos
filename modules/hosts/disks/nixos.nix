{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nebulis.disks;
  inherit (config.networking) hostName;
  inherit (config.nebulis.impermanence) dontBackup;
in
{
  options.nebulis.disks = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        enable custom disk configuration
      '';
    };
    isReinstalling = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        am I reinstalling and want to save the storage pool + keep /persist/save unused so I can restore data
      '';
    };
    systemd-boot = lib.mkOption {
      type = lib.types.bool;
      default = false;
    };
    grub = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        GRUB, installed for both BIOS (a BIOS boot partition on the boot disk)
        and UEFI (removable path: no EFI variables needed). For VMs whose
        firmware may be either, or keeps no variables (Hetzner Cloud, QEMU
        with a bare firmware image).
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && cfg.grub) {
      boot.loader.grub = {
        enable = true;
        efiSupport = true;
        efiInstallAsRemovable = true;
        # BIOS GRUB is x86 only; elsewhere, UEFI alone (disko adds the
        # disk for BIOS when it finds the BIOS boot partition).
        devices = lib.mkIf (!pkgs.stdenv.hostPlatform.isx86) [ "nodev" ];
      };
    })
    (lib.mkIf (cfg.enable && cfg.systemd-boot) {
      # setup systemd-boot
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
    })
    (lib.mkIf cfg.enable {
      # basic impermanence folders setup
      environment.persistence."${dontBackup}" = {
        hideMounts = true;
        directories = [
          "/var/lib/bluetooth"
          "/var/lib/nixos"
          "/var/lib/systemd/coredump"
          "/etc/NetworkManager/system-connections"
        ];
      };
    })
  ];
}
