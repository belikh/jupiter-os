# landsearch — off-grid rural land discovery, analysis & scoring service.
#
# Companion NixOS module for `callisto` (`10.1.1.3`), following the house
# conventions in `belikh/jupiter-os/modules/services/{suno-top,suno-web,roster-writer}.nix`.
#
# POLICY NOTE (`belikh/jupiter-os/docs/stack-guide.md` DRAFT v0.1):
#   `stack-guide.md` currently prescribes Go (`html/template`) + plain CSS
#   and requires an explicit owner exception before adding Python services or
#   a React/Vite SPA to `belikh/jupiter-os`. Update `docs/stack-guide.md`
#   (adding a bounded exception for `landsearch`) before opening a PR against
#   `belikh/jupiter-os`.
#
# CRITICAL `callisto` DEPLOY HAZARD (`hosts/callisto/configuration.nix`):
#   NEVER run `nixos-rebuild switch` or `nixos-rebuild test` on `callisto`.
#   Activating a generation stops `iscsid.service`/`iscsid.socket` and kills
#   the iSCSI root. Commit & push `belikh/jupiter-os` to `origin/main`, then
#   on `callisto` as root run:
#     nixos-rebuild boot --flake github:belikh/jupiter-os#callisto
#     systemctl start jupiter-pxe-publish
#     reboot
#
# Snippet to add inside `hosts/callisto/configuration.nix`:
#
#   imports = [
#     ...
#     ../../modules/services/landsearch.nix
#   ];
#
#   jupiter.services.landsearch = {
#     enable = true;
#     appDir = "/mnt/europa/landsearch/app"; # or a flake package output
#     dataDir = "/mnt/europa/landsearch";
#     importsDir = "/mnt/europa/landsearch/imports";
#   };
#
#   jupiter.services.cloudflareTunnel.extraIngress = [
#     ...
#     {
#       hostname = "landsearch.jupiter.au";
#       host = "127.0.0.1";
#       port = 8090;
#     }
#   ];
#
# Required sops secret in `secrets/secrets.yaml` (never commit plaintext):
#   landsearch_env: |
#     LANDSEARCH_DATABASE_URL=postgresql://landsearch:<alnum-password>@127.0.0.1:5432/jupiter?sslmode=disable
#
# Note: keep the password strictly `[A-Za-z0-9]` so the idempotent
# `jupiter-pg-provision-landsearch` oneshot can parse it safely without shell
# escaping hazards (same pattern as `jupiter-pg-provision-suno`).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.jupiter.services.landsearch;

  inherit (import ../lib.nix { inherit config lib pkgs; }) commonServiceHardening;

  # Declarative Python 3.14 environment matching `pyproject.toml`.
  # Note: in nixpkgs, `psycopg` links directly against nixpkgs `libpq`
  # (no separate `psycopg-binary` wheel needed). Verify attribute names with
  # `nix flake check` / `nixos-rebuild dry-build` against the active pin.
  defaultPythonEnv = pkgs.python3.withPackages (
    ps: with ps; [
      fastapi
      uvicorn
      httpx
      psycopg
      numpy
      shapely
      pydantic
      python-multipart
    ]
  );

  # Runtime environment matching `backend/config.py`.
  sharedEnv = {
    LANDSEARCH_DATA_DIR = cfg.dataDir;
    LANDSEARCH_CACHE_DIR = "${cfg.dataDir}/cache";
    LANDSEARCH_IMPORTS_DIR = cfg.importsDir;
    LANDSEARCH_FRONTEND_DIST = "${cfg.appDir}/frontend/dist";
    LANDSEARCH_HOST = cfg.host;
    LANDSEARCH_PORT = toString cfg.port;
    LANDSEARCH_MAX_NEW_PER_SOURCE = toString cfg.maxNewPerSource;
    TZ = "Australia/Brisbane";
    PYTHONUNBUFFERED = "1";
    PYTHONDONTWRITEBYTECODE = "1";
    PYTHONPATH = cfg.appDir;
  };
in
{
  options.jupiter.services.landsearch = {
    enable = lib.mkEnableOption ''
      landsearch: off-grid rural land discovery, GIS/hydro/solar/comms analysis,
      and scoring web app (`landsearch.jupiter.au`) plus weekly pipeline timer
    '';

    user = lib.mkOption {
      type = lib.types.str;
      default = "landsearch";
      description = "System user running the web and weekly pipeline units.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "landsearch";
      description = "System group owning landsearch runtime directories.";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Bind address for `landsearch-web` (loopback-only behind cloudflared).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8090;
      description = "TCP port for `landsearch-web` (verified free on callisto).";
    };

    appDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/europa/landsearch/app";
      description = ''
        Directory containing the checked-out `propertysearch` repo (specifically
        `backend/` and built `frontend/dist/`). Mounted read-only at runtime.
        Alternatively replace `ExecStart` with a flake package once vendored.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/europa/landsearch";
      description = ''
        Persistent bulk-data root on `/mnt/europa` (europa NFS tank pool,
        6.0T free). Never place growing caches/imports on callisto's 275G
        iSCSI root.
      '';
    };

    importsDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/europa/landsearch/imports";
      description = "Drop-folder for manual CSV/JSON listing or dataset imports.";
    };

    pythonPackage = lib.mkOption {
      type = lib.types.package;
      default = defaultPythonEnv;
      defaultText = lib.literalExpression "pkgs.python3.withPackages (...)";
      description = "Python interpreter closure with all backend runtime dependencies.";
    };

    databaseName = lib.mkOption {
      type = lib.types.str;
      default = "jupiter";
      description = "Fleet PostgreSQL database hosting the landsearch schema.";
    };

    databaseSchema = lib.mkOption {
      type = lib.types.str;
      default = "landsearch";
      description = "PostgreSQL schema owned by the `landsearch` role.";
    };

    databaseRole = lib.mkOption {
      type = lib.types.str;
      default = "landsearch";
      description = "PostgreSQL role provisioned with scram password from sops.";
    };

    envSecret = lib.mkOption {
      type = lib.types.str;
      default = "landsearch_env";
      description = ''
        Name of the sops secret holding an `EnvironmentFile` containing
        `LANDSEARCH_DATABASE_URL=postgresql://landsearch:<pw>@127.0.0.1:5432/jupiter?sslmode=disable`.
        Password must be `[A-Za-z0-9]` only.
      '';
    };

    maxNewPerSource = lib.mkOption {
      type = lib.types.ints.positive;
      default = 40;
      description = "Polite cap on newly fetched listings per source on each weekly run.";
    };

    weeklySchedule = lib.mkOption {
      type = lib.types.str;
      default = "Sun *-*-* 03:00:00 Australia/Brisbane";
      description = "systemd `OnCalendar` expression for the weekly search pipeline.";
    };

    weeklyRandomizedDelay = lib.mkOption {
      type = lib.types.str;
      default = "15m";
      description = "Random jitter added to `weeklySchedule` to avoid burst traffic.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.group} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = cfg.dataDir;
      description = "landsearch web and pipeline service user";
    };

    # Secret EnvironmentFile read by systemd before privilege drop (never
    # placed in the Nix store or unit file).
    sops.secrets.${cfg.envSecret} = {
      owner = "root";
      mode = "0400";
    };

    # Register the dedicated PostgreSQL role (matches ensureUsers pattern on
    # callisto; no database ownership so it stays scoped to schema `landsearch`).
    services.postgresql.ensureUsers = [
      {
        name = cfg.databaseRole;
        ensureDBOwnership = false;
      }
    ];

    # Ensure persistent NFS subdirectories exist once /mnt/europa is mounted.
    # For initial setup / staging, `deploy/setup-storage.sh` performs the same
    # idempotent directory creation.
    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0750 ${cfg.user} ${cfg.group} -"
      "d ${cfg.dataDir}/cache 0750 ${cfg.user} ${cfg.group} -"
      "d ${cfg.dataDir}/imports 0770 ${cfg.user} ${cfg.group} -"
      "d ${cfg.dataDir}/logs 0750 ${cfg.user} ${cfg.group} -"
    ];

    # Idempotent oneshot to set the `landsearch` role password from sops and
    # create/grant its dedicated schema in the shared `jupiter` database.
    # Mirrors `jupiter-pg-provision-suno` and `jupiter-pg-provision-ops`.
    systemd.services.jupiter-pg-provision-landsearch = {
      description = "Provision landsearch PostgreSQL role password and schema";
      wantedBy = [ "multi-user.target" ];
      before = [
        "landsearch-web.service"
        "landsearch-weekly.service"
      ];
      after = [
        "postgresql.service"
        "postgresql-setup.service"
      ];
      requires = [
        "postgresql.service"
        "postgresql-setup.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        env_file="${config.sops.secrets.${cfg.envSecret}.path}"
        url="$(${pkgs.gnused}/bin/sed -n 's|^LANDSEARCH_DATABASE_URL=||p' "$env_file" | head -n 1)"
        pw="$(printf '%s' "$url" | ${pkgs.gnused}/bin/sed -n 's|^postgresql://${cfg.databaseRole}:\([A-Za-z0-9]*\)@.*|\1|p')"
        if [ -z "$pw" ]; then
          echo "${cfg.envSecret}: could not parse password for role ${cfg.databaseRole} (expected LANDSEARCH_DATABASE_URL=postgresql://${cfg.databaseRole}:<[A-Za-z0-9]>@...)" >&2
          exit 1
        fi

        ${pkgs.util-linux}/bin/runuser -u postgres -- ${config.services.postgresql.package}/bin/psql \
          -d ${cfg.databaseName} -v ON_ERROR_STOP=1 -f - <<SQL
        ALTER ROLE ${cfg.databaseRole} PASSWORD '$pw';
        GRANT CONNECT, CREATE ON DATABASE ${cfg.databaseName} TO ${cfg.databaseRole};
        CREATE SCHEMA IF NOT EXISTS ${cfg.databaseSchema} AUTHORIZATION ${cfg.databaseRole};
        GRANT USAGE, CREATE ON SCHEMA ${cfg.databaseSchema} TO ${cfg.databaseRole};
        ALTER ROLE ${cfg.databaseRole} IN DATABASE ${cfg.databaseName} SET search_path TO ${cfg.databaseSchema}, public;
        SQL
      '';
    };

    # Long-running FastAPI + uvicorn server (API + compiled `frontend/dist`).
    systemd.services.landsearch-web = {
      description = "landsearch web API and UI (127.0.0.1:${toString cfg.port})";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "postgresql.service"
        "jupiter-pg-provision-landsearch.service"
      ];
      wants = [
        "network-online.target"
        "jupiter-pg-provision-landsearch.service"
      ];
      unitConfig.RequiresMountsFor = [ cfg.dataDir ];

      environment = sharedEnv;

      serviceConfig =
        commonServiceHardening
        // {
          Type = "exec";
          User = cfg.user;
          Group = cfg.group;
          WorkingDirectory = cfg.appDir;
          EnvironmentFile = config.sops.secrets.${cfg.envSecret}.path;
          ExecStart = "${cfg.pythonPackage}/bin/uvicorn backend.api:app --host ${cfg.host} --port ${toString cfg.port} --proxy-headers --forwarded-allow-ips=127.0.0.1";
          Restart = "on-failure";
          RestartSec = "10s";

          ReadOnlyPaths = [ cfg.appDir ];
          ReadWritePaths = [
            "${cfg.dataDir}/cache"
            "${cfg.dataDir}/imports"
            "${cfg.dataDir}/logs"
          ];
          # Python asyncio/socketpair benefits from AF_UNIX alongside TCP.
          RestrictAddressFamilies = lib.mkForce [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
        };
    };

    # Weekly discovery, enrichment & scoring pipeline.
    systemd.services.landsearch-weekly = {
      description = "landsearch weekly listing discovery and analysis pipeline";
      after = [
        "network-online.target"
        "postgresql.service"
        "jupiter-pg-provision-landsearch.service"
      ];
      wants = [
        "network-online.target"
        "jupiter-pg-provision-landsearch.service"
      ];
      unitConfig.RequiresMountsFor = [ cfg.dataDir ];

      environment = sharedEnv;

      serviceConfig =
        commonServiceHardening
        // {
          Type = "oneshot";
          User = cfg.user;
          Group = cfg.group;
          WorkingDirectory = cfg.appDir;
          EnvironmentFile = config.sops.secrets.${cfg.envSecret}.path;
          ExecStart = "${cfg.pythonPackage}/bin/python -m backend.pipeline run --mode weekly";
          # Polite multi-source delta + GIS probes can take several minutes.
          TimeoutStartSec = "45min";
          # Mild CPU/IO politeness so postgres/MQTT/arcade stay responsive.
          Nice = 10;

          ReadOnlyPaths = [ cfg.appDir ];
          ReadWritePaths = [
            "${cfg.dataDir}/cache"
            "${cfg.dataDir}/imports"
            "${cfg.dataDir}/logs"
          ];
          RestrictAddressFamilies = lib.mkForce [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
        };
    };

    systemd.timers.landsearch-weekly = {
      description = "Weekly schedule for landsearch pipeline (Australia/Brisbane)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.weeklySchedule;
        Persistent = true;
        RandomizedDelaySec = cfg.weeklyRandomizedDelay;
        Unit = "landsearch-weekly.service";
      };
    };
  };
}
