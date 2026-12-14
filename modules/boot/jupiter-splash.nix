{
  config,
  lib,
  pkgs,
  ...
}:

# Jupiter OS Plymouth boot splash ("Flowing Ribbon" — jupiter-ribbon).
# Generated from the Jupiter Design System (belikh/design, jupiter.tokens.json
# v2.6.0, SGI Alt 700 + JetBrains Mono) via plymouth-themes/generate.py.
#
# Buildability: plymouth ships in nixpkgs and runs on the stock kernel, so this
# does not touch ZFS/kernel/microarch rules. Enabling it configures nixpkgs'
# boot.plymouth with this theme package and quiet splash kernel parameters.

let
  cfg = config.jupiter.boot.splash;

  # Packages the theme into share/plymouth/themes/jupiter-ribbon/ and rewrites
  # the .plymouth manifest's /usr/share/... paths to this derivation's store
  # path so nixpkgs' plymouth initrd setup relocates all assets into initramfs.
  jupiterRibbonTheme = pkgs.stdenv.mkDerivation {
    pname = "plymouth-theme-jupiter-ribbon";
    version = "2.6.0";
    src = ./themes/jupiter-ribbon;

    dontBuild = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out/share/plymouth/themes/jupiter-ribbon/dialog
      cp jupiter-ribbon.plymouth jupiter-ribbon.script frame-*.png \
        $out/share/plymouth/themes/jupiter-ribbon/
      cp dialog/*.png $out/share/plymouth/themes/jupiter-ribbon/dialog/

      substituteInPlace $out/share/plymouth/themes/jupiter-ribbon/jupiter-ribbon.plymouth \
        --replace-fail \
          "/usr/share/plymouth/themes/jupiter-ribbon" \
          "$out/share/plymouth/themes/jupiter-ribbon"
      runHook postInstall
    '';
  };
in
{
  options.jupiter.boot.splash = {
    enable = lib.mkEnableOption "Jupiter OS Plymouth boot splash (jupiter-ribbon)";
  };

  config = lib.mkIf cfg.enable {
    boot.plymouth = {
      enable = true;
      theme = "jupiter-ribbon";
      themePackages = [ jupiterRibbonTheme ];
    };

    boot.consoleLogLevel = lib.mkDefault 3;
    boot.kernelParams = [
      "quiet"
      "splash"
      "udev.log_level=3"
    ];
  };
}
