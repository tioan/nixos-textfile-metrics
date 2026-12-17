# nixos-textfile-metrics

Sandboxed writers for node_exporter's textfile collector on NixOS, plus a few writers built on them.

node_exporter's textfile collector reads `.prom` files that something else writes. On most systems that something is a root cron job writing into one shared directory. Such a job can overwrite any other job's metrics and write anywhere on the system. With this collection, each writer runs in its own systemd sandbox, as its own user, without a network. It can write nothing but its own directory, and its files are replaced atomically. A failed run keeps the previous file. Every writer on a periodic timer is listed with its interval, so a single alert rule notices any writer that stopped writing.

The collection has these modules:

| Module | What it does |
|---|---|
| `textfile-metrics` | The collector directory, sandboxed writers (`writers.<name>`) and writer directories for units defined elsewhere (`directories.<name>`) |
| `hardening` | The sandbox: one systemd profile for any service, in levels, with every exception an explicit option (`systemd.services.<name>.hardening`) |
| `state-metrics` | An app's state as metrics, from read-only queries against its database (SQLite, PostgreSQL) |
| `unit-cgroup-metrics` | CPU and memory per systemd service from its cgroup, containers included |
| `disk-health` | smartd self-tests on a staggered schedule, smartctl_exporter, and the self-test log as metrics |
| `fwupd-metrics` | Pending firmware updates from LVFS per device; never installs anything |
| `hardware-watchdog` | The hardware watchdog held by systemd (or softdog), plus a marker naming the device |
| `s3-upload-metrics` | Objects that arrived per S3 bucket, read from nginx's access log in front of an S3 server |

`nixosModules.default` imports all of them. Each one does nothing until it is enabled or given something to do. Only `hardening` declares an option on every service (`hardening.enable`, off by default).

Tested on NixOS 26.05 (x86_64-linux) with node_exporter 1.10.

## Usage

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.textfile-metrics.url = "github:tioan/nixos-textfile-metrics/v0.2.0";
  inputs.textfile-metrics.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, textfile-metrics, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [ textfile-metrics.nixosModules.default ./configuration.nix ];
    };
  };
}
```

```nix
{ pkgs, ... }:
{
  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "127.0.0.1";
  };
  services.textfileMetrics = {
    enable = true;
    metricPrefix = "mylab_";
  };

  # A writer: the script prints Prometheus text format to stdout.
  services.textfileMetrics.writers.myapp-cache = {
    script = ''
      echo "# TYPE mylab_cache_files gauge"
      echo "mylab_cache_files $(find /var/cache/myapp -type f | wc -l)"
    '';
    timer = {
      OnBootSec = "2min";
      OnUnitActiveSec = "15min";
    };
  };

  # The state of an app, as its own user, read-only.
  services.stateMetrics.jobs.shortlinks = {
    supplementaryGroups = [ "myapp" ];
    script = ''
      echo "# TYPE myapp_links gauge"
      echo "myapp_links $(sqliteQuery /var/lib/myapp/db.sqlite 'SELECT count(*) FROM links')"
    '';
  };

  services.unitCgroupMetrics.enable = true;
  services.hardwareWatchdog.enable = true;
  services.diskHealth.devices = [ "/dev/disk/by-id/nvme-Example_SSD_1TB_SERIAL" ];
}
```

## The collector and its writers

`services.textfileMetrics` points node_exporter's textfile collector at `directory` (default `/var/lib/prometheus-node-exporter-text-files`) and at every writer directory below it:

```
<directory>/*.prom                 root-owned; for root jobs and constant markers
<directory>/writers/<name>/*.prom  one directory per writer, owned by the writer's user
```

| Option | Default | Meaning |
|---|---|---|
| `enable` | `false` | the collector flags and the directories |
| `directory` | `/var/lib/prometheus-node-exporter-text-files` | what the collector reads |
| `metricPrefix` | `""` | prefix of the metrics this collection adds about itself (writer intervals, state-metrics jobs, the watchdog marker, S3 uploads) |
| `writers.<name>` | | a oneshot unit plus timer in the sandbox, see below |
| `directories.<name>` | | just a writer directory, for a long-running unit defined elsewhere; its `execStartPre` creates the directory before tmpfiles has run, its `path` goes into the unit's `ReadWritePaths` |
| `writeProm` | (read-only) | `write-prom <file> <command...>`: runs the command and writes its stdout to the file atomically |

Everything below `writers/` belongs to the module: `textfile-metrics-prune.service` deletes, at boot and on switch, each directory there that is not in `directories` (every writer is), so a removed writer's series disappear with it.

A writer:

| Option | Default | Meaning |
|---|---|---|
| `script` | | shell script with `set -euo pipefail`; prints the metrics, or writes them itself into `$TEXTFILE_DIR` with `write-prom` when `file = null` |
| `file` | `<name>.prom` | where stdout goes |
| `path` | `[ ]` | extra packages on PATH |
| `user`, `group` | a system user of the writer's name | `root` only together with an explicit `hardening.capabilities` list |
| `supplementaryGroups` | `[ ]` | for reading an app's data through its group |
| `hardening` | level `strict`, network `none`, umask `0022` | exceptions to the sandbox, as `hardening` options |
| `timer` | boot + 2 min, then every 5 min | the timer's `timerConfig`; `null` for a writer started by other units |
| `interval` | from `OnUnitActiveSec`/`OnUnitInactiveSec` | seconds between runs, for the freshness alert; `null` is not checked |
| `startOnActivation` | `true` | also run at boot and when the unit changes |
| `unit` | `{ }` | merged into `systemd.services.<name>` |
| `legacyFiles` | `[ file ]` | files in the root directory this writer used to write, removed |

### Freshness

A stopped timer leaves its unit inactive rather than failed, and its file at the last value. Every writer with an interval is therefore listed in `<directory>/textfile-writers.prom` as `<metricPrefix>textfile_writer_interval_seconds{dir="<writer directory>"}`. One rule (vmalert / Prometheus) covers them all:

```yaml
- alert: TextfileWriterStale
  expr: |
    min by (instance, dir) (
      time() - label_replace(node_textfile_mtime_seconds, "dir", "$1", "file", "(.+)/[^/]+")
    )
      > on (instance, dir)
    clamp_min(3 * max by (instance, dir) (mylab_textfile_writer_interval_seconds), 300)
  for: 10m
```

## The sandbox

`systemd.services.<name>.hardening` applies one profile instead of a block of copied directives. The header of [`modules/hardening.nix`](modules/hardening.nix) lists what each directive typically breaks.

| Option | Default | Meaning |
|---|---|---|
| `enable` | `false` | apply the profile |
| `level` | `standard` | `base` (ProtectSystem=strict, PrivateTmp, PrivateDevices, ...), `standard` (+ empty capability set, system call filter, ProtectProc), `strict` (+ MemoryDenyWriteExecute, PrivateIPC) |
| `network` | `none` | `none` (private network, AF_UNIX), `netlink` (host namespace, AF_UNIX + AF_NETLINK), `loopback` (IP to localhost only), `any` |
| `capabilities` | `[ ]` | the bounding set, also granted ambiently |
| `ambientCapabilities` | `true` | grant them ambiently |
| `systemCalls` | `[ ]` | added back after the deny list |
| `addressFamilies` | `[ ]` | on top of what `network` allows |
| `writablePaths` | `[ ]` | ReadWritePaths |
| `devices` | `[ ]` | DeviceAllow entries; non-empty turns PrivateDevices off |
| `seeProcesses` | `false` | keep /proc fully visible |
| `writeExecute` | `false` | allow W+X memory at level strict (JIT runtimes) |
| `umask` | `0077` | UMask from level standard on |

The directives are set at normal priority, so a unit that sets the same directive differently fails evaluation instead of silently winning or losing.

## State metrics

`services.stateMetrics.jobs.<name>` is a writer for an app's state: a script that queries the app's database and prints metrics. It runs as a user `state-<name>` (or `user`), without a network. `sqliteQuery <file> <sql>` opens SQLite read-only; where PostgreSQL runs, `pgQuery <database> <sql>` uses peer authentication over the local socket. Options: `script`, `description`, `path`, `intervalSeconds` (300), `user`, `group`, `supplementaryGroups`, `capabilities` (for example `CAP_DAC_READ_SEARCH` for a DynamicUser's data), `hostNetwork` (netlink in the host namespace, still no IP sockets).

Every job adds `<metricPrefix>state_metrics_last_success_timestamp_seconds{name}` and `<metricPrefix>state_metrics_interval_seconds{name}`:

```yaml
- alert: StateMetricsStale
  expr: |
    max by (instance, name) (time() - mylab_state_metrics_last_success_timestamp_seconds)
      > on (instance, name) max by (instance, name) (3 * mylab_state_metrics_interval_seconds)
  for: 5m
```

## The writers

**unit-cgroup-metrics** (`services.unitCgroupMetrics.enable`): every 15 s, for each service in `system.slice`, `unit_cgroup_cpu_seconds_total{unit}`, `unit_cgroup_memory_bytes{unit}` (page cache included) and `unit_cgroup_memory_anon_bytes{unit}`. node_exporter's systemd collector knows unit states only, and prometheus-systemd-exporter measures the main process only. For a podman unit that is conmon, not the container.

**disk-health** (`services.diskHealth.devices`, by-id paths): smartd with `-a` and staggered self-tests, short every Sunday at 03:00 + n h and extended monthly at 01:00 on day 1 + n, where n is the disk's position in the list. Also smartctl_exporter on loopback. The self-test log, which smartctl_exporter does not export, becomes `smart_selftest_running{device}`, `smart_selftest_last_passed{device,test}` and `smart_selftest_last_power_on_seconds{device,test}` (power-on time in seconds), hourly. The access to raw devices follows nixpkgs' smartctl exporter module.

**fwupd-metrics** (`services.fwupdMetrics.enable`): enables fwupd. After every metadata refresh it writes `fwupd_updates_available{device,current,latest}` and `fwupd_updates_check_timestamp_seconds`. It never installs anything: whether firmware is flashed, for example with Secure Boot or TPM-bound disk encryption in play, stays a decision made at the console.

**hardware-watchdog** (`services.hardwareWatchdog`): systemd holds the watchdog device (`RuntimeWatchdogSec`) and resets the host when PID 1 or the kernel hangs. Holding it also keeps any other process from arming it. Options: `enable`, `device` (`/dev/watchdog0`), `softdog` (the kernel's software watchdog for hosts without one, with panic and soft lockup reboots), `blacklistedModules`. With the collector enabled, `<metricPrefix>hardware_watchdog_enabled{name}` names the device. Comparing it with node_exporter's watchdog collector shows a watchdog nobody holds:

```yaml
- alert: HardwareWatchdogInactive
  expr: |
    max by (instance, name) (mylab_hardware_watchdog_enabled)
      unless on (instance, name) max by (instance, name) (node_watchdog_info{state="active"})
  for: 15m
```

**s3-upload-metrics** (`services.s3UploadMetrics`): for an S3 server (Garage, MinIO, ...) behind nginx, the objects that actually arrived, seen from the receiving side. It reads them from the access log, so it needs no bucket key and sees no content. Options: `enable`, `buckets` (bucket = key prefix that counts: `"snapshots/"` for a restic repository, `""` for every object), `logs` (include the rotated predecessor), `logGroup` (`nginx`), `interval` (`15min`) and `logFormat`. `logFormat` takes only `combined` so far, nginx's standard format with path-style requests (`PUT /<bucket>/<key>`); virtual-host-style addressing is not covered. Successful whole-object PUTs only, multipart parts excluded: `<metricPrefix>s3_new_objects_24h{bucket}` and `<metricPrefix>s3_last_new_object_timestamp_seconds{bucket}`.

## Checks

```
nix flake check
```

- `textfile-metrics-parsers` (Linux and macOS): the SMART self-test parser against hand-written ATA and NVMe samples, the S3 log parser against a log written at test time, and disk-health's smartd schedule.
- `textfile-metrics` (NixOS VM): metrics arrive, a writer cannot write outside its own directory, a failed run keeps the old file, the intervals are listed, old files are removed.
- `textfile-metrics-writers` (NixOS VM): watchdog marker, unit cgroups, fwupd, S3 uploads through the log group, and `hostNetwork` without IP sockets.

## Credits

`disk-health.nix` grants raw device access the way the NixOS smartctl exporter module does: the `disk` and `smartctl-exporter-access` groups, `CAP_SYS_RAWIO` and `CAP_SYS_ADMIN` ([NixOS/nixpkgs contributors, MIT, `nixos/modules/services/monitoring/prometheus/exporters/smartctl.nix` at ab5c18f](https://github.com/NixOS/nixpkgs/blob/ab5c18fdedfc8f9bbc9d773f10a540790e2787a7/nixos/modules/services/monitoring/prometheus/exporters/smartctl.nix#L50-L73)).

## Licence

MIT, see [LICENSE](LICENSE).
