# Pending firmware updates from LVFS as metrics. Enables fwupd, never
# installs anything: whether and when firmware is flashed stays a decision
# made at the console.
#
# fwupd-refresh.timer (shipped with the NixOS fwupd module) keeps the LVFS
# metadata current, but on a headless box nobody ever sees what it found.
# After every successful refresh - and once shortly after boot - this
# writes the pending releases per device into node_exporter's textfile
# collector:
#
#   fwupd_updates_available{device,current,latest}  releases newer than installed
#   fwupd_updates_check_timestamp_seconds            when this last ran
#
# fwupdmgr exits 2 for "no updates"; that is a normal result here, which is
# why its exit status is ignored and the JSON alone decides.
#
# Unprivileged: listing pending updates over fwupd's D-Bus API needs no
# polkit authorisation; the system bus is a Unix socket, so no network.
{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [ ./textfile-metrics.nix ];

  options.services.fwupdMetrics.enable = lib.mkEnableOption "fwupd and a textfile writer for its pending firmware updates";

  config = lib.mkIf config.services.fwupdMetrics.enable {
    services.textfileMetrics.enable = true;

    services.fwupd.enable = true;

    services.textfileMetrics.writers.fwupd-updates-metric = {
      description = "Pending fwupd firmware updates for node_exporter's textfile collector";
      file = "fwupd.prom";
      path = [
        config.services.fwupd.package
        pkgs.jq
      ];
      unit = {
        after = [ "fwupd.service" ];
        wants = [ "fwupd.service" ];
        # fwupdmgr keeps a small client cache; the private /tmp is enough.
        environment.HOME = "/tmp";
      };
      script = ''
        out=$(fwupdmgr get-updates --json --no-unreported-check --no-metadata-check 2>/dev/null || true)
        case "$out" in "{"*) ;; *) out='{}' ;; esac
        echo "# HELP fwupd_updates_available Firmware releases newer than the installed version, per device."
        echo "# TYPE fwupd_updates_available gauge"
        printf '%s' "$out" | jq -r '(.Devices // [])[]
          | "fwupd_updates_available{device=\"\(.Name | gsub("\""; ""))\",current=\"\(.Version // "")\",latest=\"\(.Releases[0].Version // "")\"} \(.Releases | length)"'
        echo "# HELP fwupd_updates_check_timestamp_seconds Last time pending firmware updates were checked."
        echo "# TYPE fwupd_updates_check_timestamp_seconds gauge"
        echo "fwupd_updates_check_timestamp_seconds $(date +%s)"
      '';
      timer.OnBootSec = "10min";
    };
    systemd.services.fwupd-refresh.onSuccess = [ "fwupd-updates-metric.service" ];
  };
}
