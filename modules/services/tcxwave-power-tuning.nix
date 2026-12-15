{
  config,
  lib,
  pkgs,
  ...
}:

# Power/kernel tuning for the Toshiba TCx Wave units (4x retail-POS terminals,
# model 6140-E45: Intel Core i5-6300U — Skylake-U, dual-core/4-thread, 15W
# TDP, full HWP/EPP support — with integrated HD Graphics 520 (Gen9) driving a
# built-in 15" touchscreen panel). CPU/GPU/NIC/storage are confirmed against
# SUSE's YES certification for this exact model (i5-6300U, HD 520/i915,
# I219-LM/e1000e, SanDisk Z400s SATA SSD). These run a Chromium dashboard 24/7
# at near-idle CPU load, so the win is almost entirely in idle power: deep
# C-states, a GPU that can power down its display link between repaints, and
# runtime PM everywhere else.
#
# Kernel: deliberately the stock nixpkgs default (no linuxPackages_latest, no
# CachyOS). These hosts boot from ZFS root, and the default kernel is the one
# ZFS always supports AND cache.nixos.org always has built — the old tree's
# per-host kernel picks were a primary reason it couldn't build.
let
  cfg = config.jupiter.tcxWavePowerTuning;
in
{
  options.jupiter.tcxWavePowerTuning = {
    enable = lib.mkEnableOption "TCx Wave power/kernel tuning (TLP, zram, i915, initrd slimming)";
  };

  config = lib.mkIf cfg.enable {
    # GPU (i915 / Skylake Gen9, eDP panel): PSR lets the display controller
    # power down the link entirely while content is static — and a dashboard
    # is static almost all the time between refreshes. FBC additionally cuts
    # memory-bandwidth power whenever it *is* actively scanning out. RC6 covers
    # render-engine idle. fastboot skips a redundant modeset when firmware
    # already matches.
    #
    # NOTE (kernel 6.18): `enable_rc6` and `fastboot` are silently ignored —
    # they were removed from the i915 module in recent kernels (the boot log
    # prints `unknown parameter 'enable_rc6' ignored`, and neither appears in
    # /sys/module/i915/parameters). Only enable_fbc / enable_psr still take
    # effect. Left in place as documentation of intent rather than rewritten
    # piecemeal — needs a proper pass over which tunables still exist.
    #
    # Deliberately NOT capping processor.max_cstate / intel_idle.max_cstate:
    # deep C-states between repaints are exactly where we want it sitting.
    #
    # Deliberately NOT passing mitigations=off: these boxes render Chromium
    # against arbitrary remote (Home Assistant dashboard) content, so CPU
    # vulnerability mitigations stay on.
    boot.kernelParams = [
      "i915.enable_rc6=1"
      "i915.enable_fbc=1"
      "i915.enable_psr=1"
      "i915.fastboot=1"
      "nmi_watchdog=0" # one less periodic timer interrupt; no hardlockup detection needed on an appliance
      # Allow the nct6775 kernel module (loaded by services.tcxwave) to bind to
      # the NCT6793D Super-I/O despite ACPI opregion overlap, exposing fan2_input
      # (CPU fan RPM), rail voltages, and pwm4 (2x20 customer LCD backlight) via
      # standard sysfs hwmon without needing raw /dev/port I/O.
      "acpi_enforce_resources=lax"
      "quiet"
    ];

    boot.kernel.sysctl = {
      "vm.swappiness" = 1; # prefer zram below; only spill to disk if truly desperate
    };

    # Boot speed: this fleet is fixed, known hardware booting from local disk,
    # not a generic NixOS ISO that has to cope with anything. No bootloader menu
    # to wait on, and a quiet, parallel initrd instead of a serial one.
    boot.loader.timeout = 0;

    # Skip NixOS's broad default initrd module set (covers arbitrary unknown
    # hardware) and list only what this specific, known machine needs to find
    # its root device and basic input. The 128GB SSD is a SanDisk Z400s on the
    # SATA/AHCI bus (confirmed by SUSE's YES cert for the 6140-E45 — ahci.ko);
    # this chassis has no NVMe slot. sd_mod is required for SCSI/SATA disk block
    # devices, xhci_pci is needed for USB host controllers on Skylake, and uas
    # helps with USB storage/installers.
    boot.initrd.includeDefaultModules = false;
    boot.initrd.availableKernelModules = [
      "ahci"
      "xhci_pci"
      "usb_storage"
      "uas"
      "usbhid"
      "sd_mod"
    ];

    # No beep hardware worth a kernel module on a touchscreen kiosk appliance.
    boot.blacklistedKernelModules = [ "pcspkr" ];

    # Quieter console = fewer synchronous framebuffer writes during boot.
    boot.consoleLogLevel = 3;

    # The ZFS root pool here is tiny (root + nix only, no bulk data), so a
    # default-sized ARC just steals RAM Chromium could use. These units have
    # 8GB, so the 512MB cap below is deliberately conservative.
    #
    # zfs_txg_timeout batches writes further apart, meaning fewer storage
    # wakeups — at the cost of a wider data-loss window on power loss.
    # Acceptable: kiosks are stateless appliances, nothing irreplaceable lives
    # here.
    boot.extraModprobeConfig = ''
      options zfs zfs_arc_max=536870912
      options zfs zfs_txg_timeout=30
    '';

    # zram swap instead of disk swap. lz4 keeps (de)compression overhead low,
    # and this CPU has cycles to spare for it.
    zramSwap = {
      enable = true;
      algorithm = "lz4";
      memoryPercent = 50;
    };

    # GPU userspace stack for VA-API hardware video decode (see the chromium
    # flags in modules/desktop/dashboard-kiosk.nix) — offloads video decode from
    # the CPU to the iGPU's fixed-function decoder. intel-media-driver (iHD) is
    # the actively maintained driver for Gen9 Skylake graphics (the legacy i965
    # driver targets Gen4-8 and isn't the right pick here).
    hardware.graphics = {
      enable = true;
      extraPackages = [
        pkgs.intel-media-driver
        pkgs.libvdpau-va-gl
      ];
    };

    # Pin the iHD VA-API driver for Gen9 Skylake graphics rather than relying
    # on driver auto-probe.
    environment.variables.LIBVA_DRIVER_NAME = "iHD";

    # TLP owns runtime power management: CPU governor + energy/perf hint, SATA/
    # PCIe link power, USB autosuspend, Wake-on-LAN, audio codec power-save.
    # CPU_ENERGY_PERF_POLICY only works because Skylake has full HWP support —
    # it lets the CPU itself bias every P-state decision toward efficiency
    # instead of a fixed governor curve.
    services.tlp = {
      enable = true;
      settings = {
        CPU_SCALING_GOVERNOR_ON_AC = "powersave";
        CPU_ENERGY_PERF_POLICY_ON_AC = "power";
        SATA_LINKPWR_ON_AC = "min_power";
        PCIE_ASPM_ON_AC = "powersupersave";
        RUNTIME_PM_ON_AC = "auto";
        # Never autosuspend the display GPU via generic PCI runtime PM — these
        # boxes exist to show a screen, and i915's own RC6/PSR (enabled above)
        # already cover the actually-meaningful power saving on this device.
        RUNTIME_PM_DRIVER_DENYLIST = "i915";
        USB_AUTOSUSPEND = 1;
        WOL_DISABLE = "Y";
        SOUND_POWER_SAVE_ON_AC = 1;
      };
    };

    # Keeps a thermally-constrained terminal chassis from ever needing to
    # throttle hard by trimming proactively instead.
    services.thermald.enable = true;

    # Diagnostics only — TLP already continuously enforces the equivalent of
    # `powertop --auto-tune`, so we don't also run powertop's one-shot tuning
    # (the two would fight over the same sysfs knobs).
    environment.systemPackages = [ pkgs.powertop ];

    # A kiosk has no operator tailing `journalctl` day to day, and every
    # persisted log line is a write the disk had to wake up for.
    # (`extraConfig` was removed upstream in the 2026-09-16 nixpkgs bump;
    # settings.Journal writes the same journald.conf keys.)
    services.journald.settings.Journal = {
      Storage = "volatile";
      RuntimeMaxUse = "64M";
    };

    # 0f66:4500 udev rules live in toshiba-tcxwave-tools (services.tcxwave,
    # enabled in modules/desktop/tcxwave-kiosk.nix) so Interface 01 (MSR) and
    # Interface 02 (2x20 LCD) get /dev/tcxwave-{msr,lcd} symlinks while
    # Interface 03 (firmware upgrade, Usage 0xA000) stays locked to 0600 root:root.
    #
    # Grant ha-linux-agent (User=io, groups video + i2c) access only to the safe
    # TCxWave/RAPL actuator nodes:
    # - NCT6793D hwmon pwm4 (2x20 customer LCD backlight, 0-255)
    # - Intel RAPL package energy_uj (read) and PL1/PL2 limits (write)
    # - Intel PCH i801_smbus /dev/i2c-* (ATmega168P front control panel at 0x20)
    services.udev.extraRules = ''
      SUBSYSTEM=="hwmon", ATTR{name}=="nct6793", ACTION=="add|change", TEST=="pwm4", RUN+="${pkgs.coreutils}/bin/chgrp video /sys%p/pwm4", RUN+="${pkgs.coreutils}/bin/chmod g+w /sys%p/pwm4"
      SUBSYSTEM=="powercap", KERNEL=="intel-rapl:0", ACTION=="add|change", TEST=="energy_uj", RUN+="${pkgs.coreutils}/bin/chgrp video /sys%p/energy_uj", RUN+="${pkgs.coreutils}/bin/chmod g+r /sys%p/energy_uj"
      SUBSYSTEM=="powercap", KERNEL=="intel-rapl:0", ACTION=="add|change", TEST=="constraint_0_power_limit_uw", RUN+="${pkgs.coreutils}/bin/chgrp video /sys%p/constraint_0_power_limit_uw", RUN+="${pkgs.coreutils}/bin/chmod g+w /sys%p/constraint_0_power_limit_uw"
      SUBSYSTEM=="powercap", KERNEL=="intel-rapl:0", ACTION=="add|change", TEST=="constraint_1_power_limit_uw", RUN+="${pkgs.coreutils}/bin/chgrp video /sys%p/constraint_1_power_limit_uw", RUN+="${pkgs.coreutils}/bin/chmod g+w /sys%p/constraint_1_power_limit_uw"
      SUBSYSTEM=="i2c-dev", ATTRS{name}=="SMBus I801 adapter*", MODE="0660", GROUP="i2c"
    '';

    # Re-trigger udev on switch so already-running kiosks pick up the hwmon,
    # powercap, and i2c-dev permissions without waiting for a reboot.
    systemd.services.tcxwave-ha-sysfs-retrigger = {
      description = "Re-trigger udev events for TCxWave and RAPL ha-linux-agent nodes";
      after = [ "systemd-udevd.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${config.systemd.package}/bin/udevadm trigger --subsystem-match=hwmon --subsystem-match=powercap --subsystem-match=i2c-dev --action=change";
        RemainAfterExit = true;
      };
    };
  };
}
