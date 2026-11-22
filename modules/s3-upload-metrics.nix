# What actually arrived in S3 buckets, seen from the receiving side: for an
# S3 server (Garage, MinIO, ...) behind nginx, the successful uploads per
# bucket, read from nginx's access log. A second opinion to the backup
# clients' own reports, and the only signal at all for a client that
# reports nothing.
#
# From the access log, so it needs no key to any bucket and sees no
# content: successful PUTs per bucket, only counts and times leave the
# script. Path-style requests only (`PUT /<bucket>/<key>`) in nginx's
# standard combined format; virtual-host-style addressing puts the bucket
# into the Host header, which that format does not log. For a restic
# repository count only `snapshots/` (one object per backup); for other
# buckets every object counts. Multipart parts are not whole objects and
# do not count.
#
#   <metricPrefix>s3_new_objects_24h{bucket}                     objects in the last 24 h
#   <metricPrefix>s3_last_new_object_timestamp_seconds{bucket}   newest object, 0 if none
#
# A sandboxed writer of textfile-metrics.nix: reads the logs through
# `logGroup`, writes nothing but its own directory, no network.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.services.s3UploadMetrics;
  prefix = config.services.textfileMetrics.metricPrefix;

  script = import ./s3-upload-metrics-script.nix { inherit pkgs prefix; };
in
{
  imports = [ ./textfile-metrics.nix ];

  options.services.s3UploadMetrics = {
    enable = lib.mkEnableOption "upload counts per S3 bucket from nginx's access log";

    buckets = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        "host-a-backups" = "snapshots/";
        "app-exports" = "";
      };
      description = ''
        Buckets to report, each with the key prefix an object must have to
        count: "snapshots/" for a restic repository (one object per
        backup), "" for every object.
      '';
    };

    logs = mkOption {
      type = types.listOf types.str;
      example = [
        "/var/log/nginx/access.log.1"
        "/var/log/nginx/access.log"
      ];
      description = ''
        nginx access logs to read. Include the rotated predecessor, so the
        newest upload is still found right after a rotation. Missing files
        are skipped.
      '';
    };

    logFormat = mkOption {
      type = types.enum [ "combined" ];
      default = "combined";
      description = ''
        Format of the logs: nginx's standard combined format with
        path-style requests. The only one so far; an enum so that more can
        be added without breaking existing configurations.
      '';
    };

    logGroup = mkOption {
      type = types.str;
      default = "nginx";
      description = "Group the logs are readable through; the writer gets it as a supplementary group.";
    };

    interval = mkOption {
      type = types.str;
      default = "15min";
      description = "Time between two runs, as a systemd time span.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.textfileMetrics.enable = true;

    services.textfileMetrics.writers.s3-upload-metrics = {
      description = "Uploads per backup bucket for node_exporter's textfile collector";
      file = "s3-uploads.prom";
      supplementaryGroups = [ cfg.logGroup ];
      script = "${script} ${lib.escapeShellArg (builtins.toJSON cfg.buckets)} ${lib.escapeShellArg (builtins.toJSON cfg.logs)}";
      timer = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
      };
    };
  };
}
