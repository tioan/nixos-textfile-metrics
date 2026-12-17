# node_exporter's textfile collector, with every writer in a sandbox that
# can write its own files and nothing else.
#
# Layout under `directory`:
#
#   <directory>/*.prom                 root-owned; only for writers that are
#                                      root jobs anyway (an upgrade, a backup)
#   <directory>/writers/<name>/*.prom  one directory per writer, owned by the
#                                      writer's user, 0755
#
# A directory below writers/ that no configuration declares any more is
# removed at boot and on switch (textfile-metrics-prune.service): node_exporter
# would otherwise serve the last values of a removed writer for ever.
#
# node_exporter reads both: the textfile flag is repeatable and takes a glob
# (node_exporter >= 1.8). A writer's user owns only its own directory and
# its unit sees the filesystem read-only apart from it (ProtectSystem=strict
# via hardening.nix), so a broken or compromised writer can neither
# fake another writer's metrics nor write anywhere else.
#
# Two ways in:
#
#   writers.<name>      a oneshot unit plus timer; the script prints the
#                       metrics to stdout, the module writes them atomically
#                       to writers/<name>/<file> - or, with file = null, the
#                       script writes its files itself with `write-prom`.
#   directories.<name>  just the directory, for a unit defined elsewhere (a
#                       long-running exporter bridge, several units sharing
#                       one user); that unit puts the path into its own
#                       ReadWritePaths.
#
# Files are written as "<dir>/.<file>.tmp" and renamed, because the collector
# reads whatever is there whenever it is scraped; a failing run keeps the
# previous file. Moving a writer here from the root directory removes its old
# file there (legacyFiles), so the two never export the same series twice.
#
# Freshness: a stopped or disabled timer leaves the unit inactive rather
# than failed and the file at its last value. So every writer with a
# periodic timer is listed with its interval in one static file,
#
#   <metricPrefix>textfile_writer_interval_seconds{dir="<writer directory>"}
#
# and an alert rule can compare it with node_textfile_mtime_seconds (see
# the README for one). The interval comes from the timer's
# OnUnitActiveSec/OnUnitInactiveSec, or from `interval`; a writer without
# either (event-driven, or one that rewrites only on change) is not listed
# and so not checked.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.services.textfileMetrics;

  writersRoot = "${cfg.directory}/writers";

  # "15s", "1min", "1h" ... (the systemd.time forms the writers use) to
  # seconds; null for anything else (a calendar expression, a sum).
  parseSpan =
    span:
    let
      m = builtins.match "([0-9]+) ?(s|sec|second|seconds|m|min|minute|minutes|h|hr|hour|hours|d|day|days)?" span;
      n = if m == null then 0 else lib.toInt (builtins.elemAt m 0);
      unit = if m == null then null else builtins.elemAt m 1;
      factor =
        if
          unit == null
          || lib.elem unit [
            "s"
            "sec"
            "second"
            "seconds"
          ]
        then
          1
        else if
          lib.elem unit [
            "m"
            "min"
            "minute"
            "minutes"
          ]
        then
          60
        else if
          lib.elem unit [
            "h"
            "hr"
            "hour"
            "hours"
          ]
        then
          3600
        else
          86400;
    in
    if m == null then null else n * factor;

  # The interval a timer repeats at, if it says so.
  timerInterval =
    timer:
    if timer == null then
      null
    else
      lib.findFirst (v: v != null) null (
        map (k: if timer ? ${k} then parseSpan timer.${k} else null) [
          "OnUnitActiveSec"
          "OnUnitInactiveSec"
        ]
      );

  # write-prom <file> <command...>: runs the command, writes its stdout to
  # <file> atomically - only if the command succeeded.
  writeProm = pkgs.writeShellScriptBin "write-prom" ''
    set -euo pipefail
    if [ $# -lt 2 ]; then
      echo "usage: write-prom <file.prom> <command...>" >&2
      exit 2
    fi
    out=$1
    shift
    tmp="$(dirname "$out")/.$(basename "$out").tmp"
    "$@" > "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$out"
  '';

  directoryType = types.submodule (
    { name, config, ... }:
    {
      options = {
        user = mkOption {
          type = types.str;
          default = name;
          description = "Owner of the directory.";
        };
        group = mkOption {
          type = types.str;
          default = config.user;
          description = "Group of the directory.";
        };
        legacyFiles = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "foo.prom" ];
          description = "Files in the root directory this writer used to write, removed by tmpfiles.";
        };
        path = mkOption {
          type = types.str;
          readOnly = true;
          default = "${writersRoot}/${name}";
          description = "The directory itself.";
        };
        execStartPre = mkOption {
          type = types.str;
          readOnly = true;
          # chown -R: files of a former owner (the writer changed its user,
          # or a run left its .tmp behind) would otherwise be in the way of a
          # user without CAP_DAC_OVERRIDE - root included.
          default = "+${pkgs.writeShellScript "textfile-dir-${name}" ''
            ${pkgs.coreutils}/bin/install -d -m 0755 ${writersRoot}
            ${pkgs.coreutils}/bin/install -d -m 0755 -o ${config.user} -g ${config.group} ${writersRoot}/${name}
            ${pkgs.coreutils}/bin/chown -R ${config.user}:${config.group} ${writersRoot}/${name}
          ''}";
          description = ''
            ExecStartPre= entry that creates the directory as root and hands
            it and its files to the owner, for a
            unit that writes it: on the first switch with a new writer the
            unit can start before tmpfiles has created the directory. Such a unit lists the directory as "-<path>"
            in ReadWritePaths=: a missing path fails the namespace setup even
            of a "+" command.
          '';
        };
      };
    }
  );

  writerType = types.submodule (
    { name, config, ... }:
    {
      options = {
        description = mkOption {
          type = types.str;
          default = "Textfile metrics: ${name}";
          description = "The unit's description.";
        };

        script = mkOption {
          type = types.lines;
          description = ''
            Shell script, run with `set -euo pipefail`. With `file` set it
            prints Prometheus text format to stdout; with `file = null` it
            writes into $TEXTFILE_DIR itself, with `write-prom`. Either way
            a failure keeps the previous files.
          '';
        };

        file = mkOption {
          type = types.nullOr types.str;
          default = "${name}.prom";
          description = "File the script's stdout goes to; null if the script writes its own files.";
        };

        path = mkOption {
          type = types.listOf types.package;
          default = [ ];
          description = "Extra packages on the script's PATH.";
        };

        user = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            User to run as. null: a static system user of the writer's name,
            created here. "root" only together with an explicit
            `hardening.capabilities` list, which is then all root keeps - for
            what a capability alone does not do as another user (SQLite
            opens a WAL database read-only only as root).
          '';
        };

        group = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Primary group; null keeps the user's own.";
        };

        supplementaryGroups = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Extra groups, for reading an app's data through its group.";
        };

        hardening = mkOption {
          type = types.attrsOf types.anything;
          default = { };
          example = {
            network = "netlink";
            capabilities = [ "CAP_NET_ADMIN" ];
          };
          description = ''
            Exceptions to the sandbox, as options of hardening.nix
            (`systemd.services.<name>.hardening`). The defaults are level
            "strict", network "none", umask "0022".
          '';
        };

        timer = mkOption {
          type = types.nullOr (types.attrsOf types.str);
          default = {
            OnBootSec = "2min";
            OnUnitActiveSec = "5min";
          };
          description = "timerConfig of the writer's timer; null for a writer started by other units only.";
        };

        interval = mkOption {
          type = types.nullOr types.ints.positive;
          default = timerInterval config.timer;
          defaultText = lib.literalExpression "the timer's OnUnitActiveSec/OnUnitInactiveSec in seconds, else null";
          description = ''
            Seconds between two runs, for the freshness alert
            (the README's rule fires when no file in the writer's directory
            was written for three intervals, at least five minutes). null:
            not checked - for a writer that is event-driven or rewrites only
            on change.
          '';
        };

        startOnActivation = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Also run at boot and whenever the unit changes on a switch, so a
            moved or changed writer does not leave a gap until its timer.
          '';
        };

        unit = mkOption {
          type = types.attrsOf types.anything;
          default = { };
          example = {
            after = [ "fwupd.service" ];
            serviceConfig.LoadCredential = [ "token:/run/secrets/token" ];
          };
          description = "Merged into systemd.services.<name>: ordering, credentials, triggers.";
        };

        legacyFiles = mkOption {
          type = types.listOf types.str;
          default = lib.optional (config.file != null) config.file;
          defaultText = lib.literalExpression "[ file ]";
          description = "Files in the root directory this writer used to write, removed by tmpfiles.";
        };
      };
    }
  );

  # One line per checked writer, in the writer's directory as the collector
  # reports it (the `file` label minus the file name).
  intervalFile = pkgs.writeText "textfile-writers.prom" (
    let
      checked = lib.filterAttrs (_: w: w.interval != null) cfg.writers;
      m = "${cfg.metricPrefix}textfile_writer_interval_seconds";
      line = name: w: "${m}{dir=\"${cfg.directories.${name}.path}\"} ${toString w.interval}";
    in
    lib.optionalString (checked != { }) (
      lib.concatStringsSep "\n" (
        [
          "# HELP ${m} Seconds between two runs of a textfile writer; its files are stale after three."
          "# TYPE ${m} gauge"
        ]
        ++ lib.mapAttrsToList line checked
      )
      + "\n"
    )
  );

  # Everything below writers/ belongs to this module, so what is not
  # declared is left over from a removed writer.
  pruneWriters = pkgs.writeShellScript "textfile-metrics-prune" ''
    set -euo pipefail
    find ${lib.escapeShellArg writersRoot} -mindepth 1 -maxdepth 1 -type d \
      ${
        lib.concatMapStrings (n: "! -name ${lib.escapeShellArg n} ") (lib.attrNames cfg.directories)
      }-print -exec rm -rf -- {} +
  '';

  userOf = name: w: if w.user == null then name else w.user;

  mkWriterService =
    name: w:
    let
      dir = cfg.directories.${name}.path;
      run = pkgs.writeShellScript "${name}-run" ''
        set -euo pipefail
        ${
          if w.file != null then
            ''
              tmp=${lib.escapeShellArg "${dir}/.${w.file}.tmp"}
              {
              ${w.script}
              } > "$tmp"
              chmod 0644 "$tmp"
              mv "$tmp" ${lib.escapeShellArg "${dir}/${w.file}"}
            ''
          else
            w.script
        }
      '';
    in
    lib.mkMerge [
      {
        inherit (w) description;
        path = [
          writeProm
          pkgs.coreutils
        ]
        ++ w.path;
        environment.TEXTFILE_DIR = dir;
        wantedBy = lib.optional w.startOnActivation "multi-user.target";
        after = [ "systemd-tmpfiles-setup.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStartPre = [ cfg.directories.${name}.execStartPre ];
          ExecStart = run;
          User = userOf name w;
          Group = lib.mkIf (w.group != null) w.group;
          SupplementaryGroups = w.supplementaryGroups;
        };
        hardening = {
          enable = true;
          level = lib.mkDefault "strict";
          network = lib.mkDefault "none";
          umask = lib.mkDefault "0022";
        }
        // w.hardening
        // {
          # "-": optional at namespace setup, so the root ExecStartPre can
          # still create a missing directory; ExecStart gets it writable.
          writablePaths = [ "-${dir}" ] ++ (w.hardening.writablePaths or [ ]);
        };
      }
      w.unit
    ];
in
{
  imports = [ ./hardening.nix ];

  options.services.textfileMetrics = {
    enable = lib.mkEnableOption "node_exporter's textfile collector with sandboxed writers";

    directory = mkOption {
      type = types.str;
      default = "/var/lib/prometheus-node-exporter-text-files";
      description = "Directory node_exporter's textfile collector reads; writers get subdirectories below it.";
    };

    metricPrefix = mkOption {
      type = types.str;
      default = "";
      example = "mylab_";
      description = "Prefix of the metrics that this module and the modules built on it add about themselves.";
    };

    writeProm = mkOption {
      type = types.package;
      readOnly = true;
      default = writeProm;
      description = "The `write-prom <file> <command...>` helper, for units defined elsewhere.";
    };

    directories = mkOption {
      type = types.attrsOf directoryType;
      default = { };
      description = "Writer directories, keyed by writer name.";
    };

    writers = mkOption {
      type = types.attrsOf writerType;
      default = { };
      description = "Sandboxed textfile writers, keyed by name; the name is also the unit's and, by default, the user's.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        services.prometheus.exporters.node.enabledCollectors = [ "textfile" ];
        services.prometheus.exporters.node.extraFlags = [
          "--collector.textfile.directory=${cfg.directory}"
          "--collector.textfile.directory=${writersRoot}/*"
        ];

        # The declared names are part of the script, so a switch that
        # removes a writer changes the unit and runs it again.
        systemd.services.textfile-metrics-prune = {
          description = "Remove the directories of removed textfile writers";
          wantedBy = [ "multi-user.target" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = pruneWriters;
          };
          hardening = {
            enable = true;
            level = "strict";
            # The directories belong to the (removed) writers' users.
            capabilities = [ "CAP_DAC_OVERRIDE" ];
            writablePaths = [ "-${writersRoot}" ];
          };
        };

        systemd.tmpfiles.settings."10-textfile-metrics" = {
          # Root-owned and world-readable: node_exporter reads it as its own
          # user; only root jobs write here directly.
          ${cfg.directory}.d = {
            user = "root";
            group = "root";
            mode = "0755";
          };
          ${writersRoot}.d = {
            user = "root";
            group = "root";
            mode = "0755";
          };
        }
        // lib.mapAttrs' (
          _: d:
          lib.nameValuePair d.path {
            d = {
              inherit (d) user group;
              mode = "0755";
            };
          }
        ) cfg.directories
        // lib.listToAttrs (
          lib.concatMap (d: map (f: lib.nameValuePair "${cfg.directory}/${f}" { r = { }; }) d.legacyFiles) (
            lib.attrValues cfg.directories
          )
        );
      }

      (lib.mkIf (cfg.writers != { }) {
        assertions = lib.flatten (
          lib.mapAttrsToList (name: w: [
            {
              assertion = w.user != "root" || (w.hardening.capabilities or [ ]) != [ ];
              message = "services.textfileMetrics.writers.${name}: user root needs an explicit hardening.capabilities list.";
            }
            {
              assertion = w.user != null || lib.stringLength name <= 31;
              message = "services.textfileMetrics.writers.${name}: name too long for a user name - set `user`.";
            }
          ]) cfg.writers
        );

        services.textfileMetrics.directories = lib.mapAttrs (name: w: {
          user = userOf name w;
          group =
            if w.group != null then
              w.group
            else if w.user == null then
              name
            else
              config.users.users.${w.user}.group;
          inherit (w) legacyFiles;
        }) cfg.writers;

        users.users = lib.mapAttrs (name: _: {
          isSystemUser = true;
          group = name;
          description = "textfile metrics writer ${name}";
        }) (lib.filterAttrs (_: w: w.user == null) cfg.writers);
        users.groups = lib.mapAttrs (_: _: { }) (lib.filterAttrs (_: w: w.user == null) cfg.writers);

        # Copied at every switch and boot (C+ replaces it).
        systemd.tmpfiles.settings."10-textfile-metrics"."${cfg.directory}/textfile-writers.prom"."C+" = {
          user = "root";
          group = "root";
          mode = "0644";
          argument = "${intervalFile}";
        };

        systemd.services = lib.mapAttrs mkWriterService cfg.writers;

        systemd.timers = lib.mapAttrs (_: w: {
          wantedBy = [ "timers.target" ];
          timerConfig = w.timer;
        }) (lib.filterAttrs (_: w: w.timer != null) cfg.writers);
      })
    ]
  );
}
