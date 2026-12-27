{
  lib,
  buildGoModule,
}:

# garden-designer-server — pure-stdlib Go HTTP server for garden.jupiter.au
# (Cedar Vale irrigation & Mammotion Luba 3 work-area CAD designer).
# Serves pre-built @belikh/jupiter-* static assets from GARDEN_DIST_DIR,
# atomic plan JSON/Markdown/PNG persistence in GARDEN_PLAN_DIR, and live
# Home Assistant MCP proxy routes under /api/mammotion/*.
buildGoModule {
  pname = "garden-designer-server";
  version = "0.1.0";

  src = ./.;

  vendorHash = null;

  ldflags = [ "-s" ];

  doCheck = true;

  meta = with lib; {
    description = "Cedar Vale irrigation and Mammotion Luba 3 CAD server for garden.jupiter.au";
    mainProgram = "garden-designer-server";
    license = licenses.mit;
    platforms = platforms.linux;
  };
}
