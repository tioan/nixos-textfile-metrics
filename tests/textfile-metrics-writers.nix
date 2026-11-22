# The single writers of the collection in a VM: each one's metrics reach
# node_exporter with the configured prefix, from inside its sandbox.
#
# - hardware-watchdog: systemd holds softdog's /dev/watchdog0, the marker
#   names it;
# - unit-cgroup-metrics: CPU and memory of a running service;
# - fwupd-metrics: fwupd without devices or metadata still yields the check
#   timestamp;
# - s3-upload-metrics: reads an nginx log through the log group alone;
# - state-metrics with hostNetwork: netlink, but still no IP socket.
#
# disk-health needs SMART-capable disks; its parser and schedule are in
# textfile-metrics-parsers.nix.
#
# `modules` is the directory holding the collection's modules.
{ pkgs, modules }:
let
  dir = "/var/lib/prometheus-node-exporter-text-files";
in
pkgs.testers.runNixOSTest {
  name = "textfile-metrics-writers";

  nodes.machine = {
    imports = [ modules ];

    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
    };
    services.textfileMetrics.enable = true;
    services.textfileMetrics.metricPrefix = "test_";
    environment.systemPackages = [ pkgs.curl ];

    services.hardwareWatchdog = {
      enable = true;
      softdog = true;
    };

    services.unitCgroupMetrics.enable = true;

    services.fwupdMetrics.enable = true;

    # The log as nginx keeps it: a directory only its group may enter.
    users.groups.nginx = { };
    systemd.tmpfiles.rules = [ "d /var/log/nginx 0750 root nginx -" ];
    services.s3UploadMetrics = {
      enable = true;
      logs = [ "/var/log/nginx/access.log" ];
      buckets.backups = "snapshots/";
    };

    services.stateMetrics.jobs.sockets = {
      hostNetwork = true;
      path = [ pkgs.python3 ];
      script = ''
        python3 - <<'EOF'
        import socket
        for name, family, proto in [
            ("netlink", socket.AF_NETLINK, socket.NETLINK_ROUTE),
            ("inet", socket.AF_INET, 0),
        ]:
            try:
                socket.socket(family, socket.SOCK_RAW if name == "netlink" else socket.SOCK_STREAM, proto).close()
                ok = 1
            except OSError:
                ok = 0
            print(f'textfile_test_socket{{family="{name}"}} {ok}')
        EOF
      '';
    };
  };

  testScript = ''
    import time

    machine.wait_for_unit("prometheus-node-exporter.service")
    machine.wait_for_open_port(9100)

    def metrics():
        return machine.succeed("curl -sf http://127.0.0.1:9100/metrics")

    with subtest("the hardware watchdog is held and marked"):
        machine.succeed("systemctl show -p WatchdogDevice | grep -qx WatchdogDevice=/dev/watchdog0")
        machine.wait_until_succeeds("test -e ${dir}/hardware-watchdog.prom")
        assert 'test_hardware_watchdog_enabled{name="watchdog0"} 1' in metrics()

    with subtest("unit cgroup metrics cover a running service"):
        machine.succeed("systemctl start unit-metrics.service")
        m = metrics()
        for family in ["unit_cgroup_cpu_seconds_total", "unit_cgroup_memory_bytes", "unit_cgroup_memory_anon_bytes"]:
            assert f'{family}{{unit="prometheus-node-exporter.service"}}' in m, family

    with subtest("fwupd metrics without anything to update"):
        machine.succeed("systemctl start fwupd-updates-metric.service")
        m = metrics()
        assert "fwupd_updates_check_timestamp_seconds " in m
        assert "fwupd_updates_available{" not in m

    with subtest("s3 upload metrics read the log through the group"):
        stamp = time.strftime("%d/%b/%Y:%H:%M:%S +0000", time.gmtime())
        machine.succeed(
            "install -m 0640 -g nginx /dev/null /var/log/nginx/access.log",
            f"echo '192.0.2.1 - - [{stamp}] \"PUT /backups/snapshots/a HTTP/1.1\" 200 0 \"-\" \"test\"' >> /var/log/nginx/access.log",
        )
        machine.succeed("systemctl start s3-upload-metrics.service")
        assert 'test_s3_new_objects_24h{bucket="backups"} 1' in metrics()
        # Without the group the log stays closed: the writer is not root.
        machine.succeed("chgrp root /var/log/nginx/access.log")
        machine.fail("systemctl start s3-upload-metrics.service")
        assert 'test_s3_new_objects_24h{bucket="backups"} 1' in metrics()

    with subtest("hostNetwork gives netlink, never IP"):
        machine.succeed("systemctl start state-metrics-sockets.service")
        m = metrics()
        assert 'textfile_test_socket{family="netlink"} 1' in m
        assert 'textfile_test_socket{family="inet"} 0' in m

    with subtest("no textfile errors"):
        assert "node_textfile_scrape_error 0" in metrics()
  '';
}
