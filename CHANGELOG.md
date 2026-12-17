# Changelog

## v0.3.0 – 2026-12-17

- Directories below `writers/` that are not in `directories` (a removed writer's) are now deleted at boot and on switch by `textfile-metrics-prune.service`, so their series no longer stay in node_exporter. Anything else that writes there has to declare its directory.

## v0.2.0 – 2026-12-12

**Breaking:** metric names follow the [Prometheus naming conventions](https://prometheus.io/docs/practices/naming/).

| Before (v0.1.0) | Now | Value |
|---|---|---|
| `smart_selftest_last_power_on_hours{device,test}` | `smart_selftest_last_power_on_seconds{device,test}` | × 3600 |

- `<metricPrefix>hardware_watchdog_enabled` keeps its name and now comes with `# HELP` and `# TYPE` lines.
- disk-health's HELP and TYPE lines moved to `modules/smart-selftest-help.prom`, shared by the writer and the tests.
- `checks.<system>.textfile-metrics-parsers` runs `promtool check metrics` over disk-health's output for both test disks, the hardware-watchdog file as tmpfiles writes it, and the s3-upload-metrics output.

## v0.1.0 – 2026-11-22

First release: sandboxed writers for node_exporter's textfile collector, state-metrics, unit-cgroup-metrics, disk-health, fwupd-metrics, hardware-watchdog and s3-upload-metrics.
