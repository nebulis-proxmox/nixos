# Two btrfs arrays, for a server with several disks.
#
#   system  mirrored (RAID 1): a boot partition on every disk, then /, /nix,
#           /persist, logs, and /persist/bulk for whatever needs the room
#   data    striped mirrors (RAID 10): /persist/save (application data), the
#           container images and the kubelet's storage
#
# Disks are named by /dev/disk/by-id: NVMe numbering changes between boots.
# Both arrays keep working, and the host keeps booting, with one disk gone.
# Nothing repairs itself: replace the disk (README.md, "A disk died").
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nebulis.disks.btrfsRaid;

  degradedRule = ''
    SUBSYSTEM=="block", ENV{ID_FS_TYPE}=="btrfs", TEST=="/run/btrfs-degraded", ENV{SYSTEMD_READY}="1"
  '';

  # disko creates disks in name order: the filesystem goes on the last one,
  # once the others' partitions exist.
  last = list: builtins.length list - 1;
  diskName = array: i: "${array}${toString i}";
  partition = array: i: "/dev/disk/by-partlabel/disk-${diskName array i}-main";

  subvolumes =
    mounts:
    lib.mapAttrs' (
      name: mountpoint:
      lib.nameValuePair "/${name}" {
        inherit mountpoint;
        mountOptions = [
          "compress=zstd"
          "noatime"
          "degraded"
        ];
      }
    ) mounts;

  systemMounts = {
    root = "/";
    home = "/home";
    nix = "/nix";
    persist = "/persist";
    log = "/var/log";
    ssh = "/etc/ssh";
    bulk = "/persist/bulk";
  };
  dataMounts = {
    save = "/persist/save";
    containers = "/var/lib/containers";
    kubelet = "/var/lib/kubelet";
  };

  mkArray =
    array: level: disks: mounts: withBoot:
    lib.listToAttrs (
      lib.imap0 (
        i: device:
        lib.nameValuePair (diskName array i) {
          type = "disk";
          inherit device;
          content = {
            type = "gpt";
            partitions = {
              esp = lib.mkIf withBoot {
                priority = 1;
                name = "ESP";
                size = "1G";
                type = "EF00";
                content = {
                  type = "filesystem";
                  format = "vfat";
                  mountpoint = if i == 0 then "/boot" else "/boot-${toString i}";
                  # A dead disk must not stop the boot.
                  mountOptions = [
                    "umask=0077"
                    "nofail"
                  ];
                };
              };
              main = {
                size = "100%";
              }
              // lib.optionalAttrs (i == last disks) {
                content = {
                  type = "btrfs";
                  extraArgs = [
                    "-f"
                    "-L"
                    array
                    "-d"
                    level
                    "-m"
                    level
                  ]
                  ++ lib.genList (partition array) (last disks);
                  subvolumes = subvolumes mounts;
                };
              };
            };
          };
        }
      ) disks
    );
in
{
  options.nebulis.disks.btrfsRaid = {
    enable = lib.mkEnableOption "a mirrored system array and a RAID 10 data array, both btrfs";

    system = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      example = [
        "/dev/disk/by-id/nvme-A"
        "/dev/disk/by-id/nvme-B"
      ];
      description = "Disks of the system array (RAID 1). Each gets a boot partition.";
    };

    data = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "Disks of the data array (RAID 10): at least four.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.length cfg.system >= 2;
        message = "nebulis.disks.btrfsRaid.system: RAID 1 needs two disks";
      }
      {
        assertion = builtins.length cfg.data >= 4;
        message = "nebulis.disks.btrfsRaid.data: RAID 10 needs four disks";
      }
    ];

    disko.devices.disk =
      mkArray "system" "raid1" cfg.system systemMounts true
      // mkArray "data" "raid10" cfg.data dataMounts false;

    # By label, not by the one partition disko formatted: any member will do,
    # so the array mounts when that disk is the dead one.
    fileSystems =
      let
        byLabel =
          array: mounts:
          lib.mapAttrs' (
            _: mountpoint:
            lib.nameValuePair mountpoint {
              device = lib.mkForce "/dev/disk/by-label/${array}";
              neededForBoot = true;
            }
          ) mounts;
      in
      byLabel "system" systemMounts // byLabel "data" dataMounts;

    # UEFI GRUB on every system disk, at the removable path (no EFI variables
    # to keep in step): the firmware boots whichever disk is left.
    boot.loader.grub = {
      enable = true;
      efiSupport = true;
      efiInstallAsRemovable = true;
      mirroredBoots = lib.imap0 (i: _: {
        path = if i == 0 then "/boot" else "/boot-${toString i}";
        devices = [ "nodev" ];
      }) cfg.system;
    };

    boot.initrd.supportedFilesystems = [ "btrfs" ];

    # The `degraded` mount option alone isn't enough: udev holds a btrfs
    # filesystem back from systemd until every member is there, so with a dead
    # disk the boot would end in the emergency shell. Wait for the disks, then
    # let the arrays be mounted without the missing one.
    boot.initrd.systemd.initrdBin = [ pkgs.btrfs-progs ];
    boot.initrd.systemd.services.btrfs-degraded = {
      description = "Mount the btrfs arrays without a missing disk";
      wantedBy = [ "initrd.target" ];
      after = [ "systemd-udevd.service" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig.Type = "oneshot";
      script = ''
        waited=0
        until btrfs device ready /dev/disk/by-label/system &&
          btrfs device ready /dev/disk/by-label/data; do
          if [ "$waited" -ge 30 ]; then
            echo "a disk is missing: mounting the arrays without it"
            touch /run/btrfs-degraded
            udevadm trigger --action=change --subsystem-match=block
            exit 0
          fi
          sleep 1
          waited=$((waited + 1))
        done
      '';
    };
    # Also after the switch to the real root (/run is kept): otherwise systemd
    # would take the arrays' devices for gone and unmount them.
    boot.initrd.services.udev.rules = degradedRule;
    services.udev.extraRules = degradedRule;

    # Reads everything monthly and repairs bad blocks from the mirror.
    services.btrfs.autoScrub = {
      enable = true;
      fileSystems = [
        "/"
        "/persist/save"
      ];
    };
  };
}
