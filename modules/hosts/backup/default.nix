{ lib, ... }:
{
  options.inventory.backup = lib.mkOption {
    default = null;
    description = ''
      Back the control plane up with restic. Off (null) by default. Every
      lighthouse then saves snapshots of both etcds and its mesh identity,
      encrypted with secrets/restic-password.age. Restore with
      `nebulis-restore` (README.md).
    '';
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          repository = lib.mkOption {
            type = lib.types.str;
            example = "s3:https://s3.eu-central-1.amazonaws.com/bucket/nebulis";
            description = "restic repository, off these hosts.";
          };
          environment = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              The repository needs credentials: secrets/restic-env.age holds
              them as environment variables (AWS_ACCESS_KEY_ID=...).
            '';
          };
          schedule = lib.mkOption {
            type = lib.types.str;
            default = "hourly";
            description = "systemd OnCalendar= of the backups.";
          };
          keep = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "--keep-hourly 24"
              "--keep-daily 14"
              "--keep-monthly 6"
            ];
            description = "`restic forget` retention policy.";
          };
        };
      }
    );
  };
}
