# NixOS backup module for Jupiter Things on `europa` (10.1.1.2).
#
# Runs nightly at 03:15 Australia/Brisbane:
#   1. Exports remote Cloudflare D1 `jupiter-inventory` to SQLite, checks integrity
#      and minimum row count (>= 643), and compresses with zstd to `/tank/backups/things/d1`.
#   2. Mirrors R2 buckets (`jupiter-things-private` and `jupiter-things`) via `rclone sync`.
#   3. POSTs a health heartbeat to `/things/api/private/backup/heartbeat`.
#
# All credentials are supplied strictly via `sops-nix` secret file paths at runtime;
# never commit plaintext tokens or keys into this module.

{ config, lib, pkgs, ... }:

let
  cfg = config.services.jupiterThingsBackup;
in
{
  options.services.jupiterThingsBackup = {
    enable = lib.mkEnableOption "nightly off-site backup of Jupiter Things D1 and R2 to ZFS";

    backupRoot = lib.mkOption {
      type = lib.types.str;
      default = "/tank/backups/things";
      description = "Mounted ZFS dataset path enrolled in sanoid snapshots.";
    };

    heartbeatUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://jupiter.au/things/api/private/backup/heartbeat";
      description = "Worker endpoint receiving backup completion telemetry.";
    };

    d1DatabaseId = lib.mkOption {
      type = lib.types.str;
      default = "75e617e6-0f01-470d-bcbe-d9a9a9ea8a3c";
      description = "Cloudflare D1 UUID for jupiter-inventory.";
    };

    minItemRows = lib.mkOption {
      type = lib.types.int;
      default = 643;
      description = "Minimum expected row count in `items` for integrity verification.";
    };

    environmentFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        sops-nix decrypted env file (mode 0400) providing:
        CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID,
        RCLONE_CONFIG_R2_ACCESS_KEY_ID, RCLONE_CONFIG_R2_SECRET_ACCESS_KEY,
        RCLONE_CONFIG_R2_ENDPOINT, CF_ACCESS_CLIENT_ID, CF_ACCESS_CLIENT_SECRET.
      '';
    };

    rclonePrivateBucket = lib.mkOption {
      type = lib.types.str;
      default = "r2:jupiter-things-private";
    };

    rclonePublicBucket = lib.mkOption {
      type = lib.types.str;
      default = "r2:jupiter-things";
    };

    retentionDays = lib.mkOption {
      type = lib.types.int;
      default = 30;
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.jupiter-things-backup = {
      description = "Backup Jupiter Things D1 database and R2 buckets to ZFS";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = with pkgs; [
        coreutils
        curl
        findutils
        rclone
        sqlite
        zstd
      ];

      serviceConfig = {
        Type = "oneshot";
        EnvironmentFile = cfg.environmentFile;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.backupRoot ];
        UMask = "0077";
      };

      script = ''
        set -euo pipefail

        STAMP="$(date -u +%Y-%m-%d)"
        TMPDIR="$(mktemp -d)"
        trap 'rm -rf "$TMPDIR"' EXIT

        D1_DIR="${cfg.backupRoot}/d1"
        mkdir -p "$D1_DIR" "${cfg.backupRoot}/r2-private" "${cfg.backupRoot}/r2-public"

        # 1. Export D1 SQL dump via Cloudflare REST export API (or pre-staged wrangler dump)
        SQL_FILE="$TMPDIR/jupiter-inventory.sql"
        DB_FILE="$TMPDIR/jupiter-inventory.sqlite"

        curl -sfS \
          -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
          -H "Content-Type: application/json" \
          -X POST "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/d1/database/${cfg.d1DatabaseId}/export" \
          --data '{"output_format":"polling"}' \
          -o "$TMPDIR/export-meta.json"

        # When signed URL is returned, download the SQL dump
        EXPORT_URL="$(${pkgs.jq}/bin/jq -r '.result.result.signed_url // empty' "$TMPDIR/export-meta.json")"
        if [ -n "$EXPORT_URL" ]; then
          curl -sfS "$EXPORT_URL" -o "$SQL_FILE"
        else
          echo "D1 export did not return a signed_url; inspect export job status." >&2
          exit 1
        fi

        # 2. Rebuild SQLite locally, run PRAGMA integrity_check, and verify row count
        sqlite3 "$DB_FILE" < "$SQL_FILE"
        INTEGRITY="$(sqlite3 "$DB_FILE" 'PRAGMA integrity_check;')"
        test "$INTEGRITY" = "ok"

        ITEM_COUNT="$(sqlite3 "$DB_FILE" 'SELECT count(*) FROM items;')"
        if [ "$ITEM_COUNT" -lt "${toString cfg.minItemRows}" ]; then
          echo "Integrity check failed: expected >= ${toString cfg.minItemRows} items, got $ITEM_COUNT" >&2
          exit 1
        fi

        OUT_ARCHIVE="$D1_DIR/jupiter-inventory-$STAMP.sqlite.zst"
        zstd -T0 -19 -f "$DB_FILE" -o "$OUT_ARCHIVE"
        D1_BYTES="$(stat -c%s "$OUT_ARCHIVE")"

        # Prune daily archives older than retentionDays (sanoid holds longer ZFS snapshots)
        find "$D1_DIR" -name 'jupiter-inventory-*.sqlite.zst' -mtime +${toString cfg.retentionDays} -delete

        # 3. Incremental R2 mirrors (checksum verified)
        export RCLONE_CONFIG_R2_TYPE=s3
        export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
        rclone sync --checksum --fast-list "${cfg.rclonePrivateBucket}" "${cfg.backupRoot}/r2-private"
        rclone sync --checksum "${cfg.rclonePublicBucket}" "${cfg.backupRoot}/r2-public"

        R2_PRIV_BYTES="$(du -sb "${cfg.backupRoot}/r2-private" | cut -f1)"
        R2_PUB_BYTES="$(du -sb "${cfg.backupRoot}/r2-public" | cut -f1)"

        # 4. Health heartbeat POST back to Worker
        curl -sfS -X POST "${cfg.heartbeatUrl}" \
          -H "CF-Access-Client-Id: $CF_ACCESS_CLIENT_ID" \
          -H "CF-Access-Client-Secret: $CF_ACCESS_CLIENT_SECRET" \
          -H "Content-Type: application/json" \
          --data "{\"status\":\"ok\",\"item_count\":$ITEM_COUNT,\"d1_bytes\":$D1_BYTES,\"r2_private_bytes\":$R2_PRIV_BYTES,\"r2_public_bytes\":$R2_PUB_BYTES,\"integrity_check\":\"ok\",\"completed_at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
      '';
    };

    systemd.timers.jupiter-things-backup = {
      description = "Nightly Jupiter Things backup timer (03:15 Australia/Brisbane)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 03:15:00 Australia/Brisbane";
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };
  };
}
