# SMART health of a physical host's disks: smartd runs the drives' own
# self-tests and watches their attributes, smartctl_exporter publishes the
# values on loopback for a local scraper. For bare-metal hosts only; VMs
# have no SMART to speak of. Switched on by listing the disks:
#
#   services.diskHealth.devices = [
#     "/dev/disk/by-id/nvme-Example_SSD_2TB_<serial>"
#     "/dev/disk/by-id/ata-Example_SSD_8TB_<serial>"
#   ];
#
# Listed, not autodiscovered: behind an IP-KVM a host also sees the KVM's
# virtual USB drive and virtual media, which are not worth polling. By-id
# paths with model and serial rather than kernel names, because /dev/sdX
# moves with whatever USB devices are plugged in, and the path ends up in
# the exporter's `device` label - it should say which disk it is.
#
# Schedule, staggered by position in the list so no two tests of one host
# run at the same time (a long test reads the whole disk - over ten hours
# on an 8 TB SATA SSD - and slows its I/O while it runs):
#   short     every Sunday, 03:00 for the first disk, 04:00 for the second, ...
#   extended  monthly at 01:00, on the 1st for the first disk, the 2nd for
#             the second, ...
# smartd's -a additionally checks health and attributes every 30 minutes and
# logs every change and every failed test to the journal.
#
# smartctl_exporter 0.14 does not export the self-test log, so the outcome
# of the tests goes through node_exporter's textfile collector instead
# (hourly, same `device` label as the exporter - the by-id basename):
#
#   smart_selftest_running{device}                      1 while a test runs
#   smart_selftest_last_passed{device,test}             1 = completed without error
#   smart_selftest_last_power_on_hours{device,test}     power-on hours of that test
#
# test is short/extended/other. last_passed is 0 for aborted tests too (a
# reboot during a long test, for instance) - the journal says which.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.diskHealth;
  pad = n: lib.fixedWidthString 2 "0" (toString n);
in
{
  imports = [ ./textfile-metrics.nix ];

  options.services.diskHealth.devices = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "/dev/disk/by-id/ata-Example_SSD_8TB_<serial>" ];
    description = ''
      Physical disks to self-test and monitor, as /dev/disk/by-id paths. The
      position in the list decides the test slot (see the module header).
      Empty: the module does nothing.
    '';
  };

  config = lib.mkIf (cfg.devices != [ ]) {
    services.textfileMetrics.enable = true;

    # Long tests on day 1..n of the month; 21 keeps the short-test hours
    # (03 + index) inside the day as well.
    assertions = [
      {
        assertion = lib.length cfg.devices <= 21;
        message = "services.diskHealth: at most 21 disks per host (one test slot each).";
      }
    ];

    services.smartd = {
      enable = true;
      autodetect = false;
      devices = lib.imap0 (i: device: {
        inherit device;
        options = "-a -s (S/../../7/${pad (3 + i)}|L/../${pad (1 + i)}/./01)";
      }) cfg.devices;
    };

    # Loopback only: a local scraper reads it, nothing else needs it.
    services.prometheus.exporters.smartctl = {
      enable = true;
      listenAddress = "127.0.0.1";
      inherit (cfg) devices;
    };

    # The self-test log, parsed by smart-selftest.jq (also run by the
    # parser test against synthetic samples).
    # Raw device access as an unprivileged user, the way nixpkgs' smartctl
    # exporter module does it (NixOS/nixpkgs contributors, MIT,
    # https://github.com/NixOS/nixpkgs/blob/ab5c18fdedfc8f9bbc9d773f10a540790e2787a7/nixos/modules/services/monitoring/prometheus/exporters/smartctl.nix#L50-L73):
    # the disk group for the block devices, ACL group
    # smartctl-exporter-access for the NVMe character devices (its udev rule),
    # CAP_SYS_RAWIO for SG_IO and CAP_SYS_ADMIN for NVMe admin commands.
    services.textfileMetrics.writers.smart-selftest-metric = {
      description = "SMART self-test results for node_exporter's textfile collector";
      file = "smart-selftest.prom";
      path = [
        pkgs.smartmontools
        pkgs.jq
      ];
      supplementaryGroups = [
        "disk"
        "smartctl-exporter-access"
      ];
      hardening = {
        capabilities = [
          "CAP_SYS_RAWIO"
          "CAP_SYS_ADMIN"
        ];
        devices = [
          "block-sd r"
          "block-blkext r"
          "char-nvme rw"
        ];
        systemCalls = [ "@raw-io" ];
      };
      # smartctl's exit status is a bit mask that is non-zero for many a
      # healthy disk; a disk that does not answer is left out, not a failed
      # run (the script used to run without errexit).
      script = ''
        echo "# HELP smart_selftest_running 1 while a SMART self-test runs on the disk."
        echo "# TYPE smart_selftest_running gauge"
        echo "# HELP smart_selftest_last_passed 1 if the newest self-test of this type completed without error."
        echo "# TYPE smart_selftest_last_passed gauge"
        echo "# HELP smart_selftest_last_power_on_hours Power-on hours at the newest self-test of this type."
        echo "# TYPE smart_selftest_last_power_on_hours gauge"
        for dev in ${lib.escapeShellArgs cfg.devices}; do
          smartctl -j -c -l selftest "$dev" 2>/dev/null \
            | jq -r --arg d "$(basename "$dev")" -f ${./smart-selftest.jq} || true
        done
      '';
      timer = {
        OnBootSec = "5min";
        OnUnitActiveSec = "1h";
      };
    };
  };
}
