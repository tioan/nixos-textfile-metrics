# The hardware watchdog, held by systemd.
#
# With RuntimeWatchdogSec set, PID 1 opens the watchdog device at boot and
# pings it every half timeout. If PID 1 hangs (a crash freezes it, see
# CrashAction= in systemd-system.conf(5)) or the kernel locks up, the pings
# stop and the hardware resets the host. RebootWatchdogSec (systemd's 10 min
# default) already covered a hanging shutdown; this adds the running system.
#
# Holding the device is also a guard: a watchdog device can only be open
# once, so nothing else gets it (EBUSY). Without that, any process that can
# open /dev/watchdog - the init of a system container, for instance - may
# arm it and let go without the magic close, and the hardware resets the
# host a minute later.
#
# The timeout stays the device's own ("default" - 60 s for intel_oc_wdt on
# Intel NUCs, 30 s for the ICH9 iTCO that QEMU emulates). TCO v2 cannot go
# much beyond that anyway.
#
# A host with more than one watchdog lists the others in blacklistedModules:
# the kernel numbers watchdogs in probe order, so with two drivers loading
# in parallel watchdog0 is not fixed, and the one systemd does not hold
# would be free for something else to arm.
#
# Hosts without any watchdog device (many cloud VMs) get softdog, the
# kernel's software watchdog - see the softdog option.
#
# With the textfile collector enabled, a constant marker says which device
# systemd is supposed to hold, so an alert can compare it with
# node_exporter's watchdog collector:
#
#   <metricPrefix>hardware_watchdog_enabled{name="watchdog0"} 1   (with HELP and TYPE)
#
# Test: `kill -SEGV 1` freezes systemd; the host has to reset within one
# timeout. `kill -STOP 1` does nothing (the kernel ignores SIGSTOP for
# init), and `echo c > /proc/sysrq-trigger` tests the panic path, not the
# watchdog.
{ config, lib, ... }:
let
  cfg = config.services.hardwareWatchdog;
  textfile = config.services.textfileMetrics;
  name = "${textfile.metricPrefix}hardware_watchdog_enabled";
in
{
  imports = [ ./textfile-metrics.nix ];

  options.services.hardwareWatchdog = {
    enable = lib.mkEnableOption "the hardware watchdog, held and pinged by systemd";
    device = lib.mkOption {
      type = lib.types.str;
      default = "/dev/watchdog0";
      description = "The watchdog device systemd opens (WatchdogDevice=).";
    };
    softdog = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Load the kernel's software watchdog, for hosts without a hardware one.
        It catches a hung PID 1, but not a kernel that stops running timers.
      '';
    };
    blacklistedModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "iTCO_wdt" ];
      description = "Other watchdog drivers to keep from loading, so the host has exactly one watchdog.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.settings.Manager = {
      RuntimeWatchdogSec = "default";
      WatchdogDevice = cfg.device;
    };

    boot.blacklistedKernelModules = cfg.blacklistedModules;

    # softdog is a kernel timer: a panicked kernel never fires it, and with
    # NixOS's kernel.panic=0 a panic hangs for good. So the kernel reboots on
    # its own after a panic, and a detected soft lockup becomes one. A hard
    # lockup (all CPUs with interrupts off) stays uncovered - the NMI
    # watchdog is unavailable in most VMs.
    boot.kernelModules = lib.mkIf cfg.softdog [ "softdog" ];
    boot.kernel.sysctl = lib.mkIf cfg.softdog {
      "kernel.panic" = 10;
      "kernel.softlockup_panic" = 1;
    };

    # The marker: node_exporter's watchdog collector shows every device,
    # this says which one systemd is supposed to hold. In the textfile root,
    # written by tmpfiles - a constant needs no writer of its own.
    systemd.tmpfiles.rules = lib.mkIf textfile.enable [
      ''f+ ${textfile.directory}/hardware-watchdog.prom 0644 root root - # HELP ${name} Watchdog device systemd is configured to hold.\n# TYPE ${name} gauge\n${name}{name="${baseNameOf cfg.device}"} 1\n''
    ];
  };
}
