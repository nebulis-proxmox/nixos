# Prometheus exporters. They listen on every address; the firewall only lets
# the mesh and the pod network in (trusted interfaces), so nothing is public.
{
  config,
  lib,
  ...
}:
let
  cfg = config.nebulis.monitoring;
in
{
  config = lib.mkMerge [
    # Jobs write here whether or not something scrapes it.
    { systemd.tmpfiles.rules = [ "d ${cfg.textfileDirectory} 0755 root root -" ]; }
    (lib.mkIf cfg.enable {
      services.prometheus.exporters.node = {
        enable = true;
        port = 9100;
        enabledCollectors = [ "systemd" ];
        extraFlags = [ "--collector.textfile.directory=${cfg.textfileDirectory}" ];
      };
      services.orbitae.agent.metricsListen = "0.0.0.0:9587";
      services.orbitae.lighthouse.metricsListen = "0.0.0.0:9586";
    })
  ];
}
