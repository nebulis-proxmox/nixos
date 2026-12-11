{ lib, ... }:
{
  options.nebulis.monitoring = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Serve Prometheus metrics: node_exporter (9100), the orbitae agent
        (9587) and, on lighthouses, the lighthouse API (9586). No public port
        is opened: scrape the hosts at their mesh IPs, from a host or a pod
        on the mesh.
      '';
    };
    textfileDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter-textfile";
      description = "Where jobs (backups) leave metrics for node_exporter.";
    };
  };
}
