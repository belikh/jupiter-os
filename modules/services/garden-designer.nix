# garden-designer — Cedar Vale irrigation & Mammotion Luba 3 CAD web app
# (`garden.jupiter.au`, loopback `127.0.0.1:8095` behind `jupiter-callisto`).
#
# Pure-stdlib Go 1.26 server (`pkgs/garden-designer-server`, `vendorHash = null`)
# serving pre-built `@belikh/jupiter-*` static assets from `distDir`, atomic
# plan JSON/Markdown/PNG persistence in `planDir`, and live Home Assistant MCP
# proxy routes (`/api/mammotion/*`) authenticated at activation time via sops
# key `ha_mcp_token`. See `docs/stack-guide.md` §3 (2026-12-27 entry).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.jupiter.services.gardenDesigner;

  inherit (import ../lib.nix { inherit config lib pkgs; }) commonServiceHardening;

  pkg = pkgs.callPackage ../../pkgs/garden-designer-server { };
in
{
  options.jupiter.services.gardenDesigner = {
    enable = lib.mkEnableOption ''
      garden-designer: Cedar Vale irrigation & Mammotion Luba 3 work-area CAD
      designer (`garden.jupiter.au`)
    '';

    user = lib.mkOption {
      type = lib.types.str;
      default = "garden-designer";
      description = "System user running `garden-designer.service`.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "garden-designer";
      description = "System group owning `planDir`.";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Bind address for `garden-designer` (loopback-only behind cloudflared).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8095;
      description = "TCP port for `garden-designer` (`8090` landsearch, `8092` nom-web, `8093` suno-web, `8094` arcade).";
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/mnt/europa/garden-designer";
      description = "Root directory on `/mnt/europa` holding `dist/` and `plan/`.";
    };

    haMcpBaseUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://10.1.1.72:9583";
      description = "Base URL of the Home Assistant MCP server (`81f33d0f_ha_mcp`).";
    };

    haMcpSopsKey = lib.mkOption {
      type = lib.types.str;
      default = "ha_mcp_token";
      description = "Key in `secrets/secrets.yaml` holding the Home Assistant MCP path token.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.group} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = cfg.dataDir;
      description = "garden-designer web service user";
    };

    sops.secrets.ha_mcp_token_garden = {
      key = cfg.haMcpSopsKey;
      owner = cfg.user;
      group = cfg.group;
      mode = "0400";
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0755 ${cfg.user} ${cfg.group} -"
      "d ${cfg.dataDir}/dist 0755 ${cfg.user} ${cfg.group} -"
      "d ${cfg.dataDir}/plan 0750 ${cfg.user} ${cfg.group} -"
      "Z ${cfg.dataDir}/plan 0750 ${cfg.user} ${cfg.group} -"
    ];

    systemd.services.garden-designer = {
      description = "garden-designer web UI and Mammotion API (${cfg.host}:${toString cfg.port})";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ cfg.dataDir ];

      environment = {
        GARDEN_HOST = cfg.host;
        GARDEN_PORT = toString cfg.port;
        GARDEN_DIST_DIR = "${cfg.dataDir}/dist";
        GARDEN_PLAN_DIR = "${cfg.dataDir}/plan";
        GARDEN_HA_MCP_BASE_URL = cfg.haMcpBaseUrl;
        GARDEN_HA_MCP_TOKEN_FILE = config.sops.secrets.ha_mcp_token_garden.path;
        TZ = "Australia/Brisbane";
      };

      serviceConfig = commonServiceHardening // {
        Type = "exec";
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.dataDir;
        ExecStart = lib.getExe pkg;
        Restart = "on-failure";
        RestartSec = "5s";

        ReadOnlyPaths = [ "${cfg.dataDir}/dist" ];
        ReadWritePaths = [ "${cfg.dataDir}/plan" ];
      };
    };
  };
}
