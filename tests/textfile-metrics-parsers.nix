# The parsers of the single writers, without a VM (runs on Linux and macOS):
#
# - smart-selftest.jq (disk-health.nix) against hand-written smartctl JSON
#   for an ATA and an NVMe disk: running test, newest entry per test type,
#   captive codes counted with their kind, passed/failed;
# - the s3-upload-metrics parser against a log written at test time:
#   path-style PUTs counted per bucket and key prefix, multipart parts,
#   failed and foreign requests ignored, the 24 h window, a missing log
#   skipped, the metric prefix applied;
# - disk-health.nix's smartd schedule: one short-test hour and one
#   extended-test day per disk, in list order;
# - promtool check metrics over what the writers put in a .prom file:
#   disk-health's HELP/TYPE with the parser output for both disks, the
#   hardware-watchdog marker as tmpfiles writes it, and the s3 parser's
#   output.
#
# `modules` is the directory holding the collection's modules.
{ pkgs, modules }:
let
  inherit (pkgs) lib;

  s3Parser = import (modules + "/s3-upload-metrics-script.nix") {
    inherit pkgs;
    prefix = "test_";
  };

  # Only the option values are read, so the rest of a system can stay
  # undefined.
  smartdDevices =
    (import (pkgs.path + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [
        (modules + "/default.nix")
        {
          services.diskHealth.devices = [
            "/dev/disk/by-id/ata-FIRST"
            "/dev/disk/by-id/nvme-SECOND"
          ];
        }
      ];
    }).config.services.smartd.devices;

  # hardware-watchdog's tmpfiles rule; the file's content is everything
  # after the age field, with tmpfiles' C escapes.
  watchdogRule =
    lib.findFirst (lib.hasInfix "/hardware-watchdog.prom ") null
      (import (pkgs.path + "/nixos/lib/eval-config.nix") {
        system = "x86_64-linux";
        modules = [
          (modules + "/default.nix")
          {
            services.textfileMetrics = {
              enable = true;
              metricPrefix = "test_";
            };
            services.hardwareWatchdog.enable = true;
          }
        ];
      }).config.systemd.tmpfiles.rules;

  expectedSmartd = [
    {
      device = "/dev/disk/by-id/ata-FIRST";
      options = "-a -s (S/../../7/03|L/../01/./01)";
    }
    {
      device = "/dev/disk/by-id/nvme-SECOND";
      options = "-a -s (S/../../7/04|L/../02/./01)";
    }
  ];
in
assert lib.assertMsg (
  map (d: { inherit (d) device options; }) smartdDevices == expectedSmartd
) "disk-health: unexpected smartd schedule ${builtins.toJSON smartdDevices}";
pkgs.runCommand "textfile-metrics-parsers"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.diffutils
      pkgs.prometheus.cli
    ];
    inherit watchdogRule;
  }
  ''
    set -euo pipefail

    echo "smart-selftest.jq"
    for k in ata nvme; do
      jq -r --arg d "$k-TEST" -f ${modules + "/smart-selftest.jq"} ${./textfile-metrics}/$k.json > $k.out
      diff -u ${./textfile-metrics}/$k.prom $k.out
    done
    cat ${modules + "/smart-selftest-help.prom"} ata.out nvme.out > disk-health.prom
    promtool check metrics < disk-health.prom

    echo "hardware-watchdog"
    # f+ <path> <mode> <user> <group> <age> <content>
    printf '%b' "$(printf '%s' "$watchdogRule" | cut -d' ' -f7-)" > watchdog.prom
    cat watchdog.prom
    grep -qx 'test_hardware_watchdog_enabled{name="watchdog0"} 1' watchdog.prom
    promtool check metrics < watchdog.prom

    echo "s3-upload-metrics"
    # Combined format, as nginx writes it.
    line() { # <seconds ago> <method> <path> <status>
      printf '192.0.2.1 - - [%s] "%s %s HTTP/1.1" %s 0 "-" "test"\n' \
        "$(date -u -d "@$(( $(date +%s) - $1 ))" '+%d/%b/%Y:%H:%M:%S +0000')" "$2" "$3" "$4"
    }
    {
      line 7200  PUT /restic/snapshots/aaa 200
      line 3600  PUT /restic/snapshots/bbb 200
      line 3000  PUT /restic/data/00/ccc 200
      line 2000  PUT "/restic/snapshots/ddd?partNumber=1&uploadId=x" 200
      line 1000  PUT /restic/snapshots/eee 403
      line 900   GET /restic/snapshots/aaa 200
      line 800   PUT /other/snapshots/fff 200
      line 600   PUT /exports/report.csv 200
    } > new.log
    {
      line 172800 PUT /restic/snapshots/old 200
    } > old.log
    ${s3Parser} \
      '{"restic": "snapshots/", "exports": "", "empty": ""}' \
      "[\"$PWD/old.log\", \"$PWD/missing.log\", \"$PWD/new.log\"]" > s3.out
    cat s3.out
    grep -qx 'test_s3_new_objects_24h{bucket="restic"} 2' s3.out
    grep -qx 'test_s3_new_objects_24h{bucket="exports"} 1' s3.out
    grep -qx 'test_s3_new_objects_24h{bucket="empty"} 0' s3.out
    grep -qx 'test_s3_last_new_object_timestamp_seconds{bucket="empty"} 0' s3.out
    if grep -q 'bucket="other"' s3.out; then
      echo "unlisted bucket reported" >&2
      exit 1
    fi
    # The newest counted restic object is the one from an hour ago.
    last=$(sed -n 's/^test_s3_last_new_object_timestamp_seconds{bucket="restic"} //p' s3.out)
    age=$(( $(date +%s) - last ))
    [ "$age" -ge 3600 ] && [ "$age" -lt 3700 ]
    promtool check metrics < s3.out

    touch $out
  ''
