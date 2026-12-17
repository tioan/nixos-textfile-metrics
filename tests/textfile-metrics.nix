# textfile-metrics.nix and the state-metrics jobs built on it: a writer's
# metric reaches node_exporter, a writer can write nothing outside its own
# directory, a failing run keeps the previous file, a moved writer's old file
# in the root directory is removed, and the writers with a periodic timer are
# listed with their interval for a freshness alert.
#
# `modules` is the directory holding the collection's modules.
{ pkgs, modules }:
let
  dir = "/var/lib/prometheus-node-exporter-text-files";
in
pkgs.testers.runNixOSTest {
  name = "textfile-metrics";

  nodes.machine = {
    imports = [ modules ];

    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
    };
    services.textfileMetrics.enable = true;
    services.textfileMetrics.metricPrefix = "test_";
    environment.systemPackages = [ pkgs.curl ];

    # A writer that exists only here: switching back removes it again.
    system.switch.enable = true;
    specialisation.with-gone.configuration.services.textfileMetrics.writers.gone = {
      script = ''echo "textfile_test_gone 1"'';
      timer = null;
    };

    # The well-behaved writer, started by the test only.
    services.textfileMetrics.writers.good = {
      script = ''
        if [ -e /run/good-fail ]; then
          echo "half a line"
          exit 1
        fi
        echo "# TYPE textfile_test_value gauge"
        echo "textfile_test_value 42"
      '';
      timer = null;
      startOnActivation = false;
    };

    # Tries to write everywhere it must not and reports what worked.
    services.textfileMetrics.writers.evil = {
      script = ''
        try() {
          if (echo "fake 1" > "$1") 2>/dev/null; then
            echo "textfile_test_escape{target=\"$2\"} 1"
          else
            echo "textfile_test_escape{target=\"$2\"} 0"
          fi
        }
        try ${dir}/evil.prom root
        try ${dir}/writers/good/good.prom other_writer
        try ${dir}/writers/evil.prom writers_root
        try /var/lib/evil var_lib
        try /etc/evil etc
        try /tmp/evil tmp
      '';
      timer = null;
      startOnActivation = false;
    };

    # Periodic timers in both spellings, an explicit interval, and one writer
    # that is event-driven: only the first three are listed.
    services.textfileMetrics.writers.every-min = {
      script = ''echo "textfile_test_min 1"'';
      timer = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
      };
      startOnActivation = false;
    };
    services.textfileMetrics.writers.every-2h = {
      script = ''echo "textfile_test_2h 1"'';
      timer.OnUnitInactiveSec = "2h";
      startOnActivation = false;
    };
    services.textfileMetrics.writers.calendar = {
      script = ''echo "textfile_test_cal 1"'';
      timer.OnCalendar = "daily";
      interval = 86400;
      startOnActivation = false;
    };
    services.textfileMetrics.writers.on-boot-only = {
      script = ''echo "textfile_test_boot 1"'';
      timer.OnBootSec = "10min";
      startOnActivation = false;
    };

    services.stateMetrics.jobs.t = {
      script = ''echo "textfile_test_state 7"'';
    };
  };

  testScript = ''
    machine.wait_for_unit("prometheus-node-exporter.service")
    machine.wait_for_open_port(9100)

    def metrics():
        return machine.succeed("curl -sf http://127.0.0.1:9100/metrics")

    with subtest("a writer's metric reaches node_exporter"):
        machine.succeed("systemctl start good.service")
        machine.succeed("test -f ${dir}/writers/good/good.prom")
        machine.succeed("test \"$(stat -c %U ${dir}/writers/good/good.prom)\" = good")
        assert "textfile_test_value 42" in metrics()

    with subtest("a writer whose directory is missing creates it"):
        # The first switch with a new writer can start it before tmpfiles.
        machine.succeed("rm -rf ${dir}/writers")
        machine.succeed("systemctl start good.service")
        machine.succeed("test \"$(stat -c %U:%a ${dir}/writers)\" = root:755")
        machine.succeed("test \"$(stat -c %U:%a ${dir}/writers/good)\" = good:755")

    with subtest("files of a former owner are not in the way"):
        machine.succeed("install -m 0644 -o nobody /dev/null ${dir}/writers/good/.good.prom.tmp")
        machine.succeed("install -m 0644 -o nobody /dev/null ${dir}/writers/good/good.prom")
        machine.succeed("systemctl start good.service")
        machine.succeed("grep -qx 'textfile_test_value 42' ${dir}/writers/good/good.prom")

    with subtest("a failing run keeps the previous file"):
        machine.succeed("touch /run/good-fail")
        machine.fail("systemctl start good.service")
        machine.succeed("grep -qx 'textfile_test_value 42' ${dir}/writers/good/good.prom")
        machine.succeed("rm /run/good-fail")

    with subtest("a writer cannot write outside its own directory"):
        machine.succeed("systemctl start evil.service")
        out = machine.succeed("cat ${dir}/writers/evil/evil.prom")
        print(out)
        for target in ["root", "other_writer", "writers_root", "var_lib", "etc"]:
            assert f'textfile_test_escape{{target="{target}"}} 0' in out, target
        machine.fail("test -e ${dir}/evil.prom")
        machine.fail("test -e ${dir}/writers/evil.prom")
        machine.succeed("grep -qx 'textfile_test_value 42' ${dir}/writers/good/good.prom")
        # PrivateTmp: its /tmp is its own, the host's stays clean.
        machine.fail("test -e /tmp/evil")

    with subtest("state metrics jobs run without root"):
        machine.succeed("systemctl start state-metrics-t.service")
        machine.succeed("test \"$(stat -c %U ${dir}/writers/state-metrics-t/state-t.prom)\" = state-t")
        m = metrics()
        assert "textfile_test_state 7" in m
        assert 'test_state_metrics_last_success_timestamp_seconds{name="t"}' in m
        assert 'test_state_metrics_interval_seconds{name="t"} 300' in m

    with subtest("periodic writers are listed with their interval"):
        m = metrics()
        # The collector reports the file with its full path: the rule cuts
        # off the file name and joins on the directory.
        listed = {}
        for line in m.splitlines():
            if line.startswith("test_textfile_writer_interval_seconds{"):
                d = line.split('dir="')[1].split('"')[0]
                listed[d] = int(line.rsplit(" ", 1)[1])
        w = "${dir}/writers"
        assert listed == {
            f"{w}/every-min": 60,
            f"{w}/every-2h": 7200,
            f"{w}/calendar": 86400,
            f"{w}/state-metrics-t": 300,
        }, listed

    with subtest("a moved writer's old file is removed"):
        machine.succeed("echo 'textfile_test_value 1' > ${dir}/good.prom")
        machine.succeed("systemd-tmpfiles --remove")
        machine.fail("test -e ${dir}/good.prom")
        assert "textfile_test_value 1" not in metrics()

    with subtest("a removed writer's directory and series are gone"):
        # A switch starts new units only once the targets wanting them are up.
        machine.wait_for_unit("multi-user.target")
        base = machine.succeed("readlink -f /run/current-system").strip()
        machine.succeed(f"{base}/specialisation/with-gone/bin/switch-to-configuration test")
        machine.wait_until_succeeds("test -f ${dir}/writers/gone/gone.prom")
        assert "textfile_test_gone 1" in metrics()
        machine.succeed("install -d -m 0755 -o nobody ${dir}/writers/never-declared")
        machine.succeed("install -m 0644 -o nobody /dev/null ${dir}/writers/never-declared/.x.tmp")

        machine.succeed(f"{base}/bin/switch-to-configuration test")
        machine.wait_until_fails("test -e ${dir}/writers/gone")
        machine.fail("test -e ${dir}/writers/never-declared")
        machine.succeed("grep -qx 'textfile_test_value 42' ${dir}/writers/good/good.prom")
        machine.wait_for_open_port(9100)
        assert "textfile_test_gone" not in metrics()

    with subtest("no textfile errors"):
        assert "node_textfile_scrape_error 0" in metrics()
  '';
}
