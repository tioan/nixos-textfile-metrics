# All modules of the collection; each one does nothing until it is enabled
# or given something to do.
{
  imports = [
    ./hardening.nix
    ./textfile-metrics.nix
    ./state-metrics.nix
    ./unit-cgroup-metrics.nix
    ./disk-health.nix
    ./fwupd-metrics.nix
    ./hardware-watchdog.nix
    ./s3-upload-metrics.nix
  ];
}
