# Collect container image sizes periodically and expose them via
# node_exporter's textfile collector.
#
# A systemd timer writes these metrics:
#   container_image_packed_size_bytes{image,digest}    compressed, per image
#   container_image_unpacked_size_bytes{image,digest}  on disk, per image
#   container_image_total_packed_bytes                 content store on disk
#   container_image_total_unpacked_bytes               shared layers counted once
#   container_image_count
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelabContainerImageSizes;

  collector = pkgs.writeText "collect-container-image-sizes.py" ''
    import json
    import subprocess
    import sys
    from pathlib import Path

    socket, out_dir, root = sys.argv[1:4]


    def run(*cmd):
        return subprocess.run(cmd, check=True, stdout=subprocess.PIPE, text=True).stdout


    def crictl(command, *args):
        return json.loads(run("crictl", "--runtime-endpoint", "unix://" + socket,
                              command, "-o", "json", *args))


    def snapshots(*args):
        out = run("ctr", "--address", socket, "-n", "k8s.io",
                  "snapshots", "--snapshotter", "overlayfs", *args)
        return [line.split() for line in out.splitlines()[1:]]


    parents = {r[0]: r[1] if len(r) == 3 else None for r in snapshots("ls")}
    # usage output: KEY SIZE INODES (SIZE is second-to-last column)
    sizes = {r[0]: int(r[-2]) for r in snapshots("usage", "-b") if len(r) >= 2}

    images = crictl("images")["images"]
    packed, unpacked, used = [], [], set()

    for image in images:
        names = image.get("repoTags") or image.get("repoDigests") or [image["id"]]
        labels = "{image=%s,digest=%s}" % (json.dumps(names[0]), json.dumps(image["id"]))
        packed.append((labels, int(image["size"])))

        # chainID is the snapshot of the image's top layer; walk down from it
        key = crictl("inspecti", image["id"])["info"].get("chainID")
        chain = []
        while key in parents:
            chain.append(key)
            key = parents[key]
        if chain:  # images that are not unpacked get no unpacked sample
            unpacked.append((labels, sum(sizes.get(k, 0) for k in chain)))
            used.update(chain)

    # Totals count each shared blob or layer once
    blobs = root + "/io.containerd.content.v1.content/blobs"
    total_packed = int(run("du", "-sB1", blobs).split()[0])
    total_unpacked = sum(sizes.get(k, 0) for k in used)

    lines = []


    def metric(name, text, samples):
        lines.append("# HELP %s %s" % (name, text))
        lines.append("# TYPE %s gauge" % name)
        lines.extend("%s%s %d" % (name, labels, value) for labels, value in samples)


    metric("container_image_packed_size_bytes", "Compressed image size", packed)
    metric("container_image_unpacked_size_bytes", "Unpacked size of all image layers", unpacked)
    metric("container_image_total_packed_bytes", "Disk used by the content store",
           [("", total_packed)])
    metric("container_image_total_unpacked_bytes", "Disk used by unpacked image layers",
           [("", total_unpacked)])
    metric("container_image_count", "Number of container images", [("", len(images))])

    final = Path(out_dir) / "container_image_sizes.prom"
    tmp = final.with_suffix(".prom.tmp")
    tmp.write_text("\n".join(lines) + "\n")
    tmp.replace(final)
  '';
in
{
  options.homelabContainerImageSizes = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable periodic collection of container image sizes.";
    };
    interval = lib.mkOption {
      type = lib.types.str;
      default = "10min";
      description = "How often to collect image sizes (systemd time span).";
    };
    containerdSocket = lib.mkOption {
      type = lib.types.str;
      default = "/run/k3s/containerd/containerd.sock";
      description = "Path to the containerd socket (k3s default).";
    };
    containerdRoot = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/rancher/k3s/agent/containerd";
      description = "containerd data directory (k3s default).";
    };
    textfileDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node_exporter/textfile_collector";
      description = "Directory where node_exporter reads .prom files from.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.textfileDir} 0755 root root -"
    ];

    systemd.services.collect-container-image-sizes = {
      description = "Collect container image sizes for Prometheus";
      after = [ "k3s.service" ];
      path = [
        pkgs.containerd # ctr
        pkgs.cri-tools # crictl
      ];
      environment.CRI_CONFIG_FILE = "${pkgs.writeText "crictl.yaml" "runtime-endpoint: unix://${cfg.containerdSocket}\n"}";
      serviceConfig.Type = "oneshot";
      script = ''
        exec ${pkgs.python3}/bin/python3 ${collector} ${
          lib.escapeShellArgs [
            cfg.containerdSocket
            cfg.textfileDir
            cfg.containerdRoot
          ]
        }
      '';
    };

    systemd.timers.collect-container-image-sizes = {
      description = "Timer to collect container image sizes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        RandomizedDelaySec = "1min";
      };
    };
  };
}
