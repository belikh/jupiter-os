# jupiterOS stack guide — languages, frameworks, topology

Status: DRAFT v0.1 for owner review · 2026-08-22
Companion to [style-guide.md](./style-guide.md) (ZEUS design language): that file
governs how jupiterOS *looks*; this file governs what jupiterOS *is built with*.
Where they overlap, both agree: server-rendered web, plain CSS custom properties,
no SPA frameworks, ever.

---

## 1. Topology principles

- **callisto is the serving host.** The unified platform, Postgres, the MQTT broker,
  and delegated builds live here. Everything user-facing is served from callisto.
- **europa is the NAS. Storage only.** No new services land on europa.
  Fileserver apps belong here by definition — Harmonia (binary cache serving
  `/nix/store` over HTTP) is exactly that, so it stays on europa permanently,
  not as an exception.
  - **Exception — MeshCentral (2026-09-17, owner decision).** The MeshCentral
    remote-management server (`modules/services/meshcentral.nix`) runs on
    europa. The service is management infrastructure for the fleet: it must
    outlive the hosts it manages, and callisto — the serving host — boots its
    root over iSCSI from europa and may legitimately be down when someone needs
    to reach a machine through MeshCentral. europa is the always-on host, so it
    is the only member that can carry a management plane. This is a named,
    deliberate exception; the default stays *callisto for everything
    user-facing*.
- **Cloudflare Tunnel is the perimeter.** Services bind locally; exposure happens
  through tunnels with Cloudflare Access in front. Auth-at-the-edge is the default;
  apps add their own auth only when they need identities finer than Access provides.
- **Kiosks are thin web clients.** A kiosk screen is a fullscreen browser pointed at
  the unified system. Pegasus/QML exists for gaming mode only (§6).

## 2. The unified platform

One destination absorbs everything: arcade management, suno archive browsing, wall
dashboards (Home Assistant included), future apps.

- **Shape: modular core.** One core platform owns layout, navigation, ZEUS token
  serving, and access assumptions; apps are registered modules compiled into it
  (`/arcade`, `/suno`, `/home`, …). Starts as one deployable; may split later only
  if a module demonstrably needs it.
- **Home Assistant: API-first absorb.** The platform calls HA's REST/WebSocket API
  as its data source and renders Zeus views over it. Lovelace views are replaced
  opportunistically; end state is HA headless — a service, not a surface.
- **No rewrite cliff.** Existing tools (arcade-webapp, suno-web, hasstui) keep
  working while their functions migrate into modules; absorption is incremental.

## 3. Language roster

| Domain | Language / tool | Notes |
|---|---|---|
| Apps, APIs, CLIs, TUIs | **Go** | html/template for web; charm stack for TUIs |
| OS configuration | **Nix** | `jupiter.*` module namespace, house style per CLAUDE.md |
| Glue scripts | **Bash** | §7 threshold |
| Wall dashboards | **HTML/CSS served by the platform** | consumed by kiosk browsers |
| Gaming-mode themes | **QML** (Pegasus) | bounded to theme files; no app logic lives here |
| Database | **SQL** (Postgres) | §5 |

Banned outright:

- **React, Svelte, Vue, and SPA frameworks of any kind** — burned twice, rejected
  twice. Server-rendered HTML is the product.
- **SQLite** — avoided everywhere, including "just embedded" use. New state goes to
  Postgres. (Rationale: one database to back up, tune, and reason about; fleet-wide
  Postgres on callisto, live since 2026-08-22.)
- **Node/npm as a build dependency.** No `node_modules` anywhere in the flake.
  - **Exception — MeshCentral (2026-09-17, owner decision).** MeshCentral is a
    Node.js application with no non-Node implementation. It is the fleet's only
    Node service, packaged in-tree at `pkgs/meshcentral` with nixpkgs'
    `buildNpmPackage`: the source is pinned by `fetchFromGitHub` revision and
    the dependency tree by `npmDepsHash`. No `node_modules` is committed; the
    hash pins the tree `npm ci` assembles at build time. The runtime is
    nixpkgs' `nodejs_22` (upstream's supported LTS). Do not read this as
    licence to vend another JS service without its own entry here.
- **New languages** (Python, Rust, Lua-as-logic, …) require this document changing
  first — same rule as the style guide's change process.
  - **Exception — `landsearch` (2026-12-25, owner decision).** The off-grid rural
    land discovery, GIS/hydrology/solar/comms analysis, and scoring service
    (`modules/services/landsearch.nix`) runs on `callisto` as a Python 3.14
    FastAPI/uvicorn backend (declarative `pkgs.python3.withPackages`) serving a
    pre-built static React 19 + Vite SPA built against `@belikh/jupiter-*`
    (no Node/npm on `callisto`, no `node_modules` in the flake). Production
    state lives in fleet PostgreSQL 18 (`jupiter` DB, `landsearch` schema);
    bulk caches and manual drops live under `/mnt/europa/landsearch`. SQLite is
    used only for local developer tests, never in production on `callisto`.
  - **Exception — `garden-designer` frontend bundle (2026-12-27, owner decision).**
    The Cedar Vale irrigation & Mammotion Luba 3 work-area CAD designer
    (`garden.jupiter.au`, `modules/services/garden-designer.nix`) runs on
    `callisto` (`127.0.0.1:8095`) as a pure-stdlib Go 1.26 daemon
    (`pkgs/garden-designer-server`, `vendorHash = null`) serving a pre-built
    static `@belikh/jupiter-*` client bundle and plan artifacts stored under
    `/mnt/europa/garden-designer` (no Node/npm on `callisto`, no `node_modules`
    in the flake) while proxying live Mammotion telemetry and actions to Home
    Assistant MCP (`10.1.1.72:9583`) via the sops-managed `ha_mcp_token`.

## 4. Web rules

- **Rendering:** Go `html/template`, partials over full pages. The template tree is
  the component system.
- **Styling:** plain CSS custom properties consuming ZEUS `--ze-*` tokens from a
  static `zeus-tokens.css`. No preprocessor, no Tailwind, no build step. Fonts
  self-hosted woff2.
- **Client JS: per-app choice** within hard limits — htmx, Alpine, or hand-rolled
  vanilla are all acceptable; whatever lands must be a vendored static file pinned
  by hash (htmx in arcade-webapp is the precedent), must work without a bundler,
  and must degrade to usable HTML when JS fails. No transpiled client code.
- **Serving:** behind Cloudflare Tunnel; bind to localhost/LAN only.

## 5. Data rules

- **Postgres is canonical.** App state, dashboards config, user prefs: tables on
  callisto. One cluster, one backup story (restic), schema migrations owned by the
  module that introduced them.
  - **Exception — MeshCentral (2026-09-17, owner decision).** MeshCentral's only
    supported embedded database is NeDB (`@seald-io/nedb`); the sole alternative
    it ships is MongoDB, and it has no Postgres backend. Its per-domain state
    therefore lives as files under its own data directory on europa, not in the
    fleet cluster. This is deliberate and bounded: it is management-plane state
    for MeshCentral itself, not platform state, and Postgres remains canonical
    for everything an application the platform owns needs to persist.
- **Files are artifacts, not truth.** Generated/exported things — arcade inventory
  JSON, scraped Pegasus metadata, ROM trees — live on disk where the pipeline needs
  them, but the database records what matters about them. If a file and its row
  disagree, the row wins and regeneration fixes the file.
- **MQTT streams; Postgres stores.** MQTT on callisto remains the house event bus
  (presence, sensors, kiosk chatter, automation triggers). Apps subscribe for
  reactions and persist anything they'll need later into Postgres. Nothing
  long-lived lives only in a broker topic.

## 6. TUI rules

- charm stack, non-negotiable: **bubbletea** (runtime), **lipgloss** (styling),
  **bubbles** (components), **huh** (forms). hasstui is the reference
  implementation.
- Styling uses lipgloss colors mapped from ZEUS phosphor tokens (truecolor first,
  colorprofile degradation handles the rest).
- Borders stay square (`NormalBorder`/`ThickBorder`) — geometry is boxy everywhere.

## 7. Bash threshold

Bash is glue: piping, invoking, wiring — target under ~100 lines, no real parsing
beyond grep/awk one-liners, no state machines, no JSON munging beyond `jq`. A
script that outgrows that becomes a Go subcommand or a module feature in the same
change that proves it outgrew it. systemd units prefer plain ExecStart over wrapper
scripts; when a wrapper is unavoidable it follows the same threshold.

## 8. Toolchain & dependencies

- **Go: single hard pin** from nixpkgs, fleet-wide. Every Go derivation builds with
  the same toolchain; bumping the pin is a deliberate, repo-wide commit — never a
  per-package escape hatch. The former known debt — `crush` overriding with a newer
  Go from unstable — was paid off in the 2026-09-16 nixpkgs bump: the pin now ships
  Go 1.26.7, which satisfies crush's go.mod, so the `buildGoModule.override` and the
  whole `nixpkgs-unstable` input are gone (`modules/core/crush.nix`). Back to one
  Go toolchain, no per-package escape hatch.
- **Vendored third-party assets** (htmx, AriaNg): allowed, stored in-tree or fetched
  by fixed hash in Nix, updated by deliberate commits. Never pulled at runtime,
  never via package managers.
- **Flake inputs** follow the existing buildability rule: justified by a registered
  host that uses them.

## 9. Packaging & verification

- Everything ships as a flake package or NixOS module; `nix flake check` stays
  green (eval-only) — `make check` is the fast gate.
- Go code: `go test ./...` green per module before merge; VM smoke tests
  (`tests/hosts/*-vm.nix`, `make test-<host>` / `make boot-smoke-<host>`) cover
  anything that claims to run as a service.
- Web changes get verified against the ZEUS preview discipline: rendered output
  seen, not asserted.

## 10. Change process

Same rule as the style guide: this document changes first, code second. A PR that
introduces a banned framework, a SQLite file, a new language, or an unpinned asset
is rejected on sight regardless of how well it works. Exceptions cost a paragraph
here explaining why the rule was wrong.
