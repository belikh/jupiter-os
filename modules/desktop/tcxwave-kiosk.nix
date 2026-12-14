{
  config,
  lib,
  ...
}:

# Shared appliance profile for the 4 TCx Wave dashboard kiosks
# (amalthea/metis/adrastea/thebe) — identical 6140-E45 units, one per room.
# Every behavioral concern that is the same across the fleet lives here so the
# per-host files can hold ONLY what actually differs per unit: hostName,
# hostId, the OS disk by-id, and the dashboard URL (plus thebe's Wi-Fi).
#
# Add new kiosk features HERE, not in hosts/<name>/configuration.nix, or the
# fleet will drift again — that is exactly how thebe lost touch-wake and the
# ha-agent launcherApps while amalthea kept them.
#
# The mosquitto broker (modules/services/mqtt.nix) runs on callisto, not on
# any kiosk — all 4 kiosks are equally broker clients, pointed at callisto's
# static DHCP-reserved IP (10.1.1.3; callisto has no DNS/mDNS resolution yet,
# same reason build-machines.nix dials it by IP). The broker is
# infrastructure, not a dashboard feature, so it stays in callisto's host
# file rather than being pulled in here. (It used to run on amalthea; moved
# 2026-07-24 so the broker isn't coupled to a kiosk's impermanent/appliance
# lifecycle.)

let
  cfg = config.jupiter.tcxWaveKiosk;
in
{
  imports = [
    ../services/tcxwave-power-tuning.nix
    ../services/tcxwave-touch-wake.nix
    ./dashboard-kiosk.nix
    # ha-agent: this profile sets jupiter.services.haAgent below.
    ../services/ha-agent.nix
    # Open-source driver + animation for the integrated customer-facing line
    # display (0x0f66:0x4500). Verified live on amalthea 2026-07-25
    # (tcxwave-cdp-anim.service running against the real hardware). See the
    # module for the reverse-engineered protocol.
    ../services/customer-display.nix
    # MSR card-swipe -> MQTT publisher (same 0x0f66:0x4500 IO Control device).
    # Grabs the reader's keyboard interface so swipes publish to MQTT instead
    # of leaking into the dashboard. Confirmed live on amalthea 2026-07-25:
    # a real swipe decodes as a correct ISO 7811 track burst end-to-end (MQTT
    # payload verified against the real hardware, not just eval). See
    # modules/services/customer-msr.nix for the protocol notes.
    ../services/customer-msr.nix
    # Tailscale client for Jupiter tailnet
    ../../modules/services/tailscale.nix
    # mqttHost default references the fleet topology module
    ../network/fleet.nix
  ];

  options.jupiter.tcxWaveKiosk = {
    enable = lib.mkEnableOption "TCx Wave dashboard kiosk appliance profile";

    dashboardUrl = lib.mkOption {
      type = lib.types.str;
      description = "Home Assistant dashboard URL this unit displays full-screen.";
      example = "https://iot.jupiter.au/main-floor/main";
    };

    disk = lib.mkOption {
      type = lib.types.str;
      description = ''
        OS disk /dev/disk/by-id path. disko will WIPE this device on install,
        so point it at the unit's real OS SSD/NVMe (NOT a data disk). Leave
        the REPLACE-ME placeholder on units that aren't installed yet.
      '';
    };

    wifi = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Join Wi-Fi via the USB adapter (thebe) instead of wired ethernet.
          A no-op on the wired units, which have a default route within ~1s
          of boot regardless.
        '';
      };

      network = lib.mkOption {
        type = lib.types.str;
        default = "jupiter.au";
        description = "SSID to join when wifi is enabled.";
      };

      psk = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          WPA PSK for the SSID. Must be set via sops secrets for deployed hosts.
          See secrets/secrets.yaml for the encrypted value.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # Stateless kiosk appliance: erase-your-darlings root so the box always
    # boots to a known-pristine state and can't accumulate drift.
    jupiter.storage = {
      profile = "impermanent";
      disk = cfg.disk;
    };

    jupiter.core.impermanence = {
      enable = true;
      persistAdminHome = false; # no personal session on a kiosk
      # Keep the Chromium profile so the HA dashboard's session/cache survive
      # reboots (faster warm-up, stays logged in), plus the admin (io) CLI
      # configs that are annoying to re-establish after an erase.
      users.kiosk.directories = [
        ".config/chromium"
        ".cache/chromium"
      ];
      users.io.directories = [
        ".gemini"
      ];
    };

    jupiter.dashboardKiosk = {
      enable = true;
      url = cfg.dashboardUrl;
    };

    # Boot splash (jupiter-ribbon) is enabled fleet-wide via modules/common.nix.

    # Cool animations on the integrated customer-facing line display (the 2x20
    # VFD behind 0x0f66:0x4500). Enabled here once for all 4 identical units;
    # the daemon autodetects the display and no-ops (retries) if absent, so a
    # unit without the peripheral just logs and waits. See
    # modules/services/customer-display.nix for the reverse-engineered protocol
    # and the animation playlist. Per-unit enablement happens at deploy time.
    jupiter.customerDisplay.enable = false;

    # MSR card-swipe -> MQTT. Enabled fleet-wide; the daemon no-ops (rescans)
    # if a unit has no MSR. See modules/services/customer-msr.nix.
    jupiter.customerMsr.enable = true;

    # Power/kernel tuning (TLP, zram, i915 power-saving): the module is
    # mkEnableOption-gated (default off — it was an ungated side-effecting
    # module until 2026-08-17), and every kiosk wants it, so flip it HERE
    # rather than per-host. A non-kiosk host importing this profile gets it
    # too, which is the point of the profile.
    jupiter.tcxWavePowerTuning.enable = true;

    # Toshiba TCxWave 6140-E45 hardware tools (tcxwave-ctl, tcxwave-display),
    # per-interface 0f66:4500 udev rules (If 1/2 accessible, If 3 firmware
    # upgrade locked to 0600 root:root), kernel modules (nct6775, i2c-i801,
    # i2c-dev, msr), and boot-time RAPL unlock (lifts BIOS Setup+0xE2E 8 W /
    # 12 W cap to stock 15 W / 25 W i5-6300U TDP).
    services.tcxwave = {
      enable = true;
      raplUnlock = {
        enable = true;
        pl1Watts = 15;
        pl2Watts = 25;
      };
    };

    # 99-toshiba-tcxwave.rules assigns If 1 (MSR) and If 2 (2x20 LCD) to plugdev;
    # tcxwave-power-tuning.nix assigns Intel i801_smbus (/dev/i2c-*) to i2c.
    users.groups.plugdev = { };
    users.groups.i2c = { };

    # Grant ha-linux-agent (User=io) access to /dev/tcxwave-{lcd,msr} and i801_smbus.
    users.users.io.extraGroups = [
      "plugdev"
      "i2c"
    ];

    # Touch-wake: power the panel off after idleTimeout and wake it on touch.
    # Exposes tcxwave-screen-power.service, which ha-agent surfaces as the
    # "screen-power" HA switch below.
    jupiter.touchWake = {
      enable = true;
      idleTimeout = 300; # 5 minutes
    };

    sops.secrets.mqtt_ha_linux_agent = { };

    # ha-agent publishes CPU/governor/EPP sensors to the broker and exposes
    # the touch-wake screen-power unit as a Home Assistant light (dimmable,
    # on/off) rather than a plain switch — a single widget instead of a
    # switch-plus-brightness-slider pair. On/off still goes through
    # tcxwave-screen-power.service (the same unit touch-wake drives), so
    # both stay in sync; brightness writes go straight to the backlight
    # ha-linux-agent already has 0666 permission on. mqttHost defaults to
    # callisto's broker, addressed by static IP (see the module header
    # comment for why not by hostname).
    jupiter.services.haAgent = {
      enable = true;
      role = "kiosk";
      mqttHost = lib.mkDefault config.jupiter.fleet.addresses.callisto;
      # 1s poll so the screen light's on/off + brightness track physical
      # button/touch changes in HA without a noticeable lag (io: "i want
      # updates every second"). Applies to every sensor this agent exposes
      # fleet-wide (CPU/session/etc too), not just the screen.
      pollIntervalSecs = 1;
      raplControl = true;
      launcherApps = [
        {
          id = "screen-power";
          name = "${config.networking.hostName} screen";
          unit = "tcxwave-screen-power.service";
          scope = "system";
          icon = "mdi:monitor";
          backlight = "";
        }
      ];
    };

    # USB Wi-Fi adapter (NetGear A6210 / MediaTek MT7612U). Only thebe has one;
    # the wired kiosks leave wifi.enable at its false default. NetworkManager
    # manages the connection declaratively via ensureProfiles with PSK from sops.
    sops.secrets.wifi_psk = lib.mkIf cfg.wifi.enable { };

    boot.kernelModules = lib.mkIf cfg.wifi.enable [ "mt76x2u" ];

    # Declarative NetworkManager profile for wifi. The PSK is NOT inlined into
    # the profile (ensureProfiles are world-readable in the nix store); instead
    # the connection marks the secret agent-owned (psk-flags = 1) and
    # nm-file-secret-agent supplies it at runtime from the sops-decrypted file
    # — the accepted modern method (see CLAUDE.md). This replaces an earlier
    # environmentFiles + envsubst + custom-service pipeline that raced the
    # ensure-profiles unit and shipped an empty PSK.
    networking.networkmanager.ensureProfiles = lib.mkIf cfg.wifi.enable {
      secrets.entries = [
        {
          matchId = cfg.wifi.network;
          matchSetting = "802-11-wireless-security";
          key = "psk";
          file = config.sops.secrets.wifi_psk.path;
        }
      ];
      profiles."${cfg.wifi.network}" = {
        connection = {
          id = cfg.wifi.network;
          type = "wifi";
          permissions = ""; # system connection (no session agent on a headless kiosk)
          autoconnect = true;
        };
        wifi = {
          ssid = cfg.wifi.network;
          mode = "infrastructure";
          hidden = false;
        };
        wifi-security = {
          auth-alg = "open";
          # jupiter.au is WPA3-Personal, SAE-only (confirmed live: every
          # jupiter.au BSSID's RSN-FLAGS list "sae" with no "psk" — unlike
          # e.g. OPTUS_31CCB8N's transition-mode "psk sae"). key-mgmt =
          # "wpa-psk" here silently broke autoconnect: NetworkManager's
          # policy-driven candidate matching (nm_policy_device_recheck_auto_activate)
          # correctly excludes a wpa-psk profile against an SAE-only AP and
          # never even attempts it — zero log output, connection just never
          # comes up on its own. A forced `nmcli connection up` bypasses that
          # candidate check and connects anyway, which is why 696336e/739be01
          # both looked verified (manual test) but never actually fixed
          # unassisted autoconnect. NM reuses the same `psk` property/secret
          # for the SAE password, so psk-flags/nm-file-secret-agent wiring
          # below is unchanged.
          key-mgmt = "sae";
          psk-flags = 1; # NM_SECRET_AGENT_OWNED — value from nm-file-secret-agent
        };
        ipv4 = {
          method = "auto";
        };
        ipv6 = {
          method = "auto";
          addr-gen-mode = "stable-privacy";
        };
      };
    };

    # NOTE: do NOT disable networking.wireless here. NetworkManager does not
    # run its own supplicant — it drives wpa_supplicant as a D-Bus backend
    # (nixpkgs' networkmanager.nix forces wireless.enable=true +
    # dbusControlled=true whenever NM is on). The D-Bus fi.w1.wpa_supplicant1
    # service only ships with the wpa_supplicant package and is only
    # registered while wireless.enable=true, so forcing it false leaves NM
    # with no Wi-Fi backend and the adapter never associates. Commit 696336e
    # made that mistake and stranded thebe offline.

    # Integrated 15" PCAP touchscreen: NO custom/kernel driver needed. The panel
    # is a USB HID multitouch device handled in-tree by `hid-multitouch`, and
    # cage/wlroots consumes it via libinput. If, on a real unit, touch is offset
    # or the panel is mounted rotated, that's a userspace calibration matrix —
    # NOT a driver — applied via a udev/libinput rule, e.g.:
    #   services.udev.extraHwdb = ''
    #     # 90° clockwise: LIBINPUT_CALIBRATION_MATRIX=0 1 0 -1 0 1
    #     evdev:name:*Touch*:* ENV{LIBINPUT_CALIBRATION_MATRIX}="..."
    #   '';
    # Left out until verified on hardware so we don't ship a wrong transform.

    # Kiosks are deliberately OFF the tailnet (nixos-review 2026-09-30): the
    # tailnet's only consumer is CI, kiosk builds and admin run over the LAN,
    # and nothing has ever used a kiosk's tailscale client. europa (control
    # plane + client) and callisto (admin) keep their clients.

    # ---- Own closure: stock baseline -----------------------------------------
    # x86-64-v3 tuning removed fleet-wide 2026-09-17 (owner decision): the
    # kiosk takes the stock nixpkgs baseline and substitutes from
    # cache.nixos.org. No microarch flag, no Harmonia dependency.
    #
    # ---- Idle-time distributed build server ---------------------------------
    # A kiosk spends ~99.9999% of its life displaying a static dashboard and
    # idling — let the rest of the fleet borrow its CPU for builds. With the
    # x86-64-v3 tuning gone there is no gccarch tag: the kiosk only handles
    # ordinary x86_64-linux derivations (the in-tree packages cache.nixos.org
    # doesn't hold).
    #
    # This is the REMOTE side of build eligibility — nix's own daemon here
    # enforces system-features against what a dispatcher requests, independent
    # of what the dispatcher's --builders string claims. Caveat carried over
    # from build-machines.nix: each kiosk only has ~7.6GiB RAM vs callisto's
    # 64GB — a large derivation (clang/llvm) landing here instead of callisto
    # risks swap-thrashing or OOM. Acceptable per that module's reasoning.
    #
    # The pubkey matches the private half deployed as nix_build_ssh_key sops
    # secret fleet-wide via modules/core/build-machines.nix.
    nix.settings.system-features = lib.mkAfter [
      "big-parallel"
    ];

    # Build server config: one job at a time using 4 cores (leaves 2 cores
    # free for the dashboard session on the 2c/4t i5-6300U).
    nix.settings.cores = 4;
    nix.settings.max-jobs = 1;

    users.users.root.openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILv1nEsuHqlA1ykn1p8wZmhhv1Y77cBxhgu2tAO3DhlP jupiter-fleet-nix-build"
    ];

    # Bluetooth + audio for the kiosk displays. Useful for connecting wireless
    # speakers/soundbars; started by default but no cost if no BT device is present.
    hardware.bluetooth = {
      enable = true;
      powerOnBoot = true;
      settings.General = {
        ControllerMode = "dual"; # Both legacy and LE (better compatibility)
        Enable = "Source,Sink,Media,Socket";
      };
    };

    services.pulseaudio = {
      enable = true;
      systemWide = false; # Per-user mode, running as the session user
    };
  };
}
