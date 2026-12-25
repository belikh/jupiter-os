{
  config,
  lib,
  pkgs,
  ...
}:

# HPE MicroServer Gen10 — the ZFS NAS and data hub.
#
# Hardware: AMD Opteron X3216 APU (2c/2t — one Excavator module, 2 integer
# cores, no SMT; family 21 model 96, so bdver4), 8GB ECC,
# Crucial MX500 500GB SSD (OS), 2× WD 18TB (tank pool / file transfer).
#
# Tuning history:
#   Phase 1 (→2026-08-16): untuned NixOS straight from cache.nixos.org.
#   Phase 2 (2026-08-16→08-13-era re-enable): jupiter.build.microarch =
#   "bdver4" — abandoned after CI run 32540930884 (2026-08-22): bdver4 is a
#   vendor -march that implies XOP/FMA4/TBM/LWP/SSE4A and RDRND (gcc bug
#   116854; this CPU lacks RDRAND entirely, per /proc/cpuinfo). zlib/gmp
#   checkPhases SIGILLed on the GH runners executing that code.
#   Phase 3 (2026-08-22→2026-09-17): "x86-64-v3". CPUID on THIS chip confirmed
#   every v3 requirement (avx avx2 bmi1 bmi2 fma f16c movbe popcnt cx16
#   sse4_2), and v3 carries none of the vintage extensions or RDRND. One level
#   fleet-wide = one shared closure family: europa, callisto and all kiosks
#   substituted identical paths from Harmonia.
#   Phase 4 (now): tuning REMOVED fleet-wide (owner decision 2026-09-17). All
#   hosts take the stock nixpkgs baseline and substitute from cache.nixos.org;
#   no gccarch tags, no Harmonia dependency for ordinary packages.
{
  imports = [
    ../../modules/common.nix
    ../../modules/storage/zfs-nas.nix
    ../../modules/storage/sanoid.nix
    ../../modules/storage/jupiter-things-backup.nix
    ../../modules/storage/zfs-tuning.nix
    ../../modules/storage/nas-nfs.nix
    ../../modules/network/nas-bond.nix
    ../../modules/network/pxe-server.nix
    ../../modules/core/ci-cache-receiver.nix
    ../../modules/services/syncthing.nix
    ../../modules/services/smart-monitoring.nix
    ../../modules/services/console-screensaver.nix
    ../../modules/services/cloudflare-tunnel.nix
    ../../modules/services/iscsi-target.nix
    ../../modules/services/suno-backup.nix
    ../../modules/services/suno-web.nix
    ../../modules/services/meshcentral.nix
  ];

  networking.hostName = "europa";
  # FIXME(maintenance-window): borrowed placeholder hostId on a LIVE ZFS host.
  # Mint a real random 8-hex hostId and apply it together with `zpool
  # reguid`/export-import at a planned maintenance window — changing it
  # remotely in git alone risks breaking tank import on the next deploy
  # (forceImportRoot=false here), so this is deliberately left as-is until
  # the operator can sit at the console.
  networking.hostId = "deadbeef"; # Stable per-host 8-char hex, required for ZFS

  # ---- Platform / kernel ---------------------------------------------------
  # The HPE MicroServer Gen10 wires its 4 data-drive bays to a Marvell 88SE9230
  # PCIe SATA HBA; only the single OS port is on the AMD FCH (which is why the
  # OS SSD always enumerates regardless). The 88SE9230 has a PCIe DMA bug: with
  # AMD IOMMU enabled its DMA strikes IOMMU-reserved memory, every AHCI
  # IDENTIFY times out, and the data drives never appear — so `tank` can't
  # import. Disabling AMD IOMMU is the proven, community-documented fix for
  # this exact machine (HPE even ships it with IOMMU off by default). This is a
  # boot *parameter* on the stock linuxPackages kernel
  boot.kernelParams = [ "amd_iommu=off" ];

  # common.nix enables the full redistributable-firmware blob fleet-wide
  # (broad hardware compat for unknown/varied peripherals — kiosks etc).
  # europa's hardware is fixed and fully known (AMD Opteron X3216 APU, no
  # discrete GPU, no wifi): that blob's nvidia/other-GPU/wifi-chipset
  # firmware can never be used here, just bloats the (already
  # microarch-tuned, cache-sensitive) closure for nothing.
  hardware.enableRedistributableFirmware = false;

  # ---- Dev / agent tooling ------------------------------------------------
  # Same reasoning as the firmware line above: common.nix defaults zed (GUI
  # editor) on for the bootstrap host, but europa is a headless STORAGE-ONLY
  # NAS with no display and no interactive dev sessions — it is pure closure
  # bloat on a bdver4-tuned, cache-sensitive host (zed even pulls a sops
  # secret decrypted on every activation for a binary that can't start).
  # Opt out; the future dev workstation (himalia) opts in.
  jupiter.core.zed.enable = false;
  # Disable Lix (needs >8GB RAM to build); use standard Nix instead
  jupiter.core.lix.enable = false;
  nix.settings.system-features = lib.mkAfter [
    "big-parallel"
  ];
  # Retain build-time outputs alongside the rooted runtime closures.
  # keep-derivations is already true, so a pinned toplevel reaches its full
  # derivation graph; keep-outputs materializes those derivations' outputs
  # (the tuned toolchain — binutils, rustc, clang, llvm, ninja, dev libs) so
  # Harmonia can serve the build closure to CI's remote builders instead of
  # them rebuilding it from source each run. Cost: europa's store grows to
  # the full build closure of the retained builds.
  nix.settings.keep-outputs = true;

  # ---- Storage profile (OS SSD) --------------------------------------------
  # Stateful root (no impermanence — the NAS needs persistent state).
  jupiter.storage.profile = "stateful";
  jupiter.storage.disk = "/dev/disk/by-id/ata-CT500MX500SSD1_1921E206022D";

  # ---- ZFS NAS layer -------------------------------------------------------
  jupiter.nas.enable = true;

  # ---- Closure: portable baseline ------------------------------------------
  # x86-64-v3 tuning REMOVED 2026-09-17 (owner decision): no microarch flag,
  # so every package is the stock nixpkgs x86_64-linux build and substitutes
  # from cache.nixos.org. Harmonia + the callisto builder still cover the
  # in-tree packages, but nothing is compiled for a non-baseline ISA any more.

  # ---- nixpkgs overlays: NONE ----------------------------------------------
  # Every europa package override was removed 2026-09-17 (owner decision).
  # The bmake and postgresql_18 `doCheck=false` overrides were both
  # cache-mitigating workarounds that backfired: bmake sits upstream of
  # `nix-manual`, so overriding it changed nix's hash and forced a source
  # build of nix (verified: pkgs.nix = qfwk7cy without it, lqi2njw with it),
  # and both packages are cache.nixos.org hits at the current pin. Leaving
  # them untouched lets them substitute — and because they substitute, their
  # flaky checkPhases never run locally, which is exactly what the overrides
  # were trying to achieve. The earlier stdenv-wide `doCheck=false` overlay
  # (removed 2026-08-16) proved the same rule at fleet scale: never rewrite a
  # derivation to dodge a check; fix the pin or let the cache carry it.

  # ---- Networking ----------------------------------------------------------
  # Static identity below the DHCP pool so iSCSI/NFS clients have a stable
  # target. Uses enp2s0f1 (the live NIC — enp2s0f0 has no link on this unit).
  networking.useDHCP = false;
  networking.interfaces.enp2s0f1.ipv4.addresses = [
    {
      # Single source of truth: this interface IS what
      # jupiter.fleet.addresses.europa (modules/network/fleet.nix) points every
      # other host at.
      address = config.jupiter.fleet.addresses.europa;
      prefixLength = 24;
    }
  ];
  networking.defaultGateway = config.jupiter.fleet.addresses.gateway;

  # Static networking leaves no nameservers behind — common.nix defers DNS to
  # DHCP, which europa disabled above, so without this /etc/resolv.conf ends
  # up empty and the box can't resolve cache.nixos.org or any substituter.
  # The UniFi gateway resolves; 1.1.1.1 is the fallback if it's ever down.
  networking.nameservers = [
    config.jupiter.fleet.addresses.gateway
    "1.1.1.1"
  ];

  # LACP bonding — disabled until the UniFi switch-side is configured.
  jupiter.nas.bond.enable = false;

  # ---- Services ------------------------------------------------------------
  # ---- ha-linux-agent (server role) ----
  # The reliability rework's first server-class deploy: one system service
  # (User=io), headless role — no session bus here, session-dependent
  # features warn-and-disable. Gains the ZFS pool sensors (zpool
  # auto-detects) plus the generic CPU/memory/disk surface; syncthing
  # sensors activate the day an api_key is provisioned (opt-in upstream).
  jupiter.services.haAgent = {
    enable = true;
    role = "server";
  };

  # Cloudflare Tunnel — fronts Harmonia cache and remaining public routes.
  jupiter.services.cloudflareTunnel = {
    enable = true;
    # Cloudflare tunnel UUID (from ~/.cloudflared/<id>.json / the dashboard).
    # The cloudflare_cert sops secret is this tunnel's credentials JSON.
    tunnelId = "aa1088b8-a0e1-4073-8567-6a9bf5fb4bd7";
    harmoniaHostname = "cache.jupiter.au";
    harmoniaPort = 5000;
    extraIngress = [
      {
        # Home Assistant MCP server (mcp-ha-connect) on the HA box at 10.1.1.72.
        # Routing left pending a use-or-delete decision. The
        # /private_<token> path is the shared secret and is NOT stored here.
        hostname = "ha-mcp.jupiter.au";
        host = config.jupiter.fleet.addresses.homeassistant;
        port = 9583;
      }
      {
        # suno-web (Suno archive browser UI, this host :8093 —
        # modules/services/suno-web.nix). Overrides the earlier LAN-only
        # stance (io, 2026-08-27): the library is now playable away from
        # home, with the trade-off accepted knowingly — the masters are
        # 35-45MB WAVs, so remote seeks/streaming are slow and heavy (no
        # transcoding layer exists). The UI has NO AUTH: anyone who finds
        # this hostname can browse, stream, and edit playlists. Put
        # Cloudflare Access (Zero Trust → Access → Applications, hostname
        # policy on suno.jupiter.au — dashboard-side, no repo change)
        # in front of it before sharing the URL around.
        hostname = "suno.jupiter.au";
        port = 8093;
      }
    ];
  };
  services.harmonia.cache.enable = false;
  services.harmonia.cache.signKeyPaths = [ config.sops.secrets.harmonia_sign_key.path ];
  services.harmonia.cache.settings = {
    real_nix_store = "/nix/store";
    nix_db_path = "/nix/var/nix/db/db.sqlite";
    enable_compression = true;
    workers = 8;
    max_connection_rate = 512;
    priority = 30;
  };
  systemd.services.harmonia.serviceConfig.ReadOnlyPaths = [ "/nix/store" ];
  networking.firewall.allowedTCPPorts = [ 5000 ];

  # Receiving side for CI's `nix copy` pushes (jupiter-ci trusted user +
  # per-build GC roots, keep last 3 main builds).
  jupiter.core.ciCacheReceiver.enable = false;

  # Syncthing hub — canonical synced copy lives on tank/personal (mirror +
  # sanoid snapshots + future restic offsite).
  jupiter.services.syncthing = {
    enable = true;
    dataDir = "/tank/personal";
    # The WebUI is the device/folder management plane; exposing it to the
    # LAN is an explicit opt-in on this trusted home segment (the module
    # default is loopback-only).
    exposeLan = true;
  };

  # SMART monitoring on all attached disks (OS SSD + WD 18TB drives).
  jupiter.storage.smartMonitoring.enable = true;

  # Jupiter Things nightly D1 + R2 backup to tank/backups/things (disabled until
  # sops-nix env file with Cloudflare D1 Export token, R2 S3 keys, and
  # THINGS_BACKUP_* Access Service Token is provisioned).
  services.jupiterThingsBackup = {
    enable = false;
    environmentFile = "/run/secrets/jupiter-things-backup.env";
  };

  # Console screensaver — Matrix rain on tty1 Login stays on tty2 (Ctrl+Alt+F2).
  jupiter.consoleScreensaver.enable = true;

  # iSCSI target backing callisto's root filesystem — see hosts/callisto/configuration.nix).
  jupiter.services.iscsiTarget = {
    enable = true;
    targetIqn = "iqn.2026-07.au.jupiter:europa:callisto-root";
    initiatorIqn = "iqn.2026-07.au.jupiter:callisto";
  };

  # Suno account backup daemon — DISABLED 2026-09-13: Suno now enforces
  # limited downloads, so the WAV backfill must stay off to preserve the
  # remaining quota. Leave the module import in place; re-enable only after
  # the quota situation is resolved.
  jupiter.services.sunoBackup.enable = false;

  # Browser UI over that archive. Two doors: direct LAN at
  # http://10.1.1.2:8093 (the fast path — streams the 35-45MB lossless
  # masters at wire speed) and the Cloudflare Tunnel at suno.jupiter.au
  # (extraIngress above) for remote playback, added 2026-08-27 after
  # originally shipping LAN-only. Indexes the archive's meta.json files in
  # memory (~40MB for the current ~18.7k clips) and refreshes every 5m to
  # pick up whatever the backfill has just pulled down.
  jupiter.services.sunoWeb = {
    enable = false;
    openFirewall = true;
  };

  # ---- MeshCentral (remote management) ------------------------------------
  # A named stack-guide §1 exception: the management plane lives on the
  # always-on NAS rather than callisto, because callisto boots its root over
  # iSCSI from europa and may legitimately be down when someone needs to reach
  # a machine through MeshCentral. Built from the owner's fork
  # (pkgs/meshcentral).
  #
  # LAN-only, direct TLS: MeshCentral terminates TLS itself on :443 and
  # generates its own server certificate; the firewall opens :443 for the
  # trusted home segment only. There is NO public ingress — no Cloudflare
  # Tunnel route and no router port-forward (owner decision 2026-09-17).
  # Agents and browsers reach it at europa's static LAN address, the same
  # address every other host already dials europa on. redirPort 0 disables the
  # :80 redirect listener.
  #
  # If this is ever exposed beyond the LAN, put an authenticating perimeter in
  # front of it first: it is a remote-control plane (stack-guide §4).
  jupiter.services.meshcentral = {
    enable = true;
    port = 443;
    aliasPort = 443;
    redirPort = 0;
    cert = config.jupiter.fleet.addresses.europa;
    certUrl = "https://${config.jupiter.fleet.addresses.europa}/";
    openFirewall = true;
  };

  # ---- sops secrets --------------------------------------------------------
  # harmonia_sign_key: private Nix binary-cache signing key for Harmonia
  # (generated via nix-store --generate-binary-cache-key).
  sops.secrets.harmonia_sign_key = { };

  environment.systemPackages = with pkgs; [
    nix-output-monitor
  ];
}
