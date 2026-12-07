# Desktop Remote-Node Companion tools & apps for logos-core-mobile-demo
# (logos-core-nim v0.6.0 Track A in-process `logos.remote.tls-tcp`, G125 (b)).
#
# Packages:
#   - `remote-tools`:
#       * `gen-remote-pair`: generates mutually enrolled desktop + mobile P-256
#         credentials (0600), `lcn.rch_snapshot` trust files (0600), desktop
#         `daemon-config.cbor` + `policy.cbor` + `keyholder.json` (with optional
#         `--sandbox` for `placement: "sandbox"` + `permission-profile.v2`),
#         and mobile `remote-app-config.cbor` (`remote.in_process`).
#       * `remote-client-smoke`: compiled with `-d:lcnDirectStaticOnly` (exact
#         Track A `InProcessRemote` runtime path) to connect over TLS-TCP to
#         desktop `logosd` and invoke the exported `openmetrics_module.get_info`.
# Apps:
#   - `desktop-remote-node`: one-command launcher for the paired desktop `logosd`.
#   - `remote-e2e`: automated end-to-end test launching desktop `logosd` and
#     connecting from `remote-client-smoke` over `logos.remote.tls-tcp`.
{
  dc,
  logos-core-nim,
}:
let
  inherit (dc)
    pkgs
    lib
    lcnGen
    deps
    nimDerivation
    logosd-nim
    logosd
    logosctl
    openmetricsDesktop
    ;

  remoteSrc = lib.fileset.toSource {
    root = ../remote;
    fileset = lib.fileset.fileFilter (f: f.hasExt "nim") ../remote;
  };

  # Pre-generate typed `openmetrics_module_calls.nim` for `remote_client_smoke`.
  remotePreparedSrc = pkgs.runCommand "logos-mobile-remote-src" {
    nativeBuildInputs = [ lcnGen ];
  } ''
    mkdir -p $out/gen
    cp ${remoteSrc}/*.nim $out/
    lcn-gen calls --out:$out/gen ${openmetricsDesktop}/openmetrics_module.cddl
  '';

  remoteTools = nimDerivation {
    pname = "logos-mobile-remote-tools";
    version = "0.1.0";
    src = remotePreparedSrc;
    buildPhase = ''
      runHook preBuild
      paths=$(sed -n 's/^--path:"\(.*\)"$/--path:\1/p' nimble.paths)
      common="--hints:off --mm:orc -d:release --noNimblePath $paths"
      mkdir -p build

      # 1. Host-side pairing + session generator (links logos_core + logos_daemon).
      nim c $common --path:${logosd-nim} \
        --nimcache:$TMPDIR/nc-pair \
        -o:build/gen-remote-pair gen_remote_pair.nim

      # 2. In-process DirectStaticOnly mobile remote smoke client (Track A, G125 (b)).
      nim c $common -d:lcnDirectStaticOnly \
        --nimcache:$TMPDIR/nc-smoke \
        -o:build/remote-client-smoke remote_client_smoke.nim

      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 build/gen-remote-pair $out/bin/gen-remote-pair
      install -Dm755 build/remote-client-smoke $out/bin/remote-client-smoke
      runHook postInstall
    '';
  };

  desktopRemoteNodeApp = pkgs.writeShellApplication {
    name = "desktop-remote-node";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.python3
    ];
    text = ''
      REMOTE_TOOLS=${remoteTools}
      LOGOSD_PKG=${logosd}
      LOGOSCTL_BIN=${logosctl}/bin/logosctl
      OPENMETRICS_PKG=${openmetricsDesktop}
      ${builtins.readFile ../remote/run-desktop-node.sh}
    '';
    meta.description = "Launch a paired desktop logosd remote node (logos.remote.tls-tcp) for mobile remote operation";
  };

  remoteE2eApp = pkgs.writeShellApplication {
    name = "remote-e2e";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      DESKTOP_REMOTE_NODE=${lib.getExe desktopRemoteNodeApp}
      REMOTE_TOOLS=${remoteTools}
      LOGOSCTL_BIN=${logosctl}/bin/logosctl
      OPENMETRICS_PKG=${openmetricsDesktop}
      ${builtins.readFile ../remote/run-remote-e2e.sh}
    '';
    meta.description = "Run end-to-end remote verification: in-process DirectStaticOnly mobile runtime calling desktop logosd over logos.remote.tls-tcp";
  };
in
{
  packages = {
    remote-tools = remoteTools;
    desktop-remote-node = desktopRemoteNodeApp;
    remote-e2e = remoteE2eApp;
  };
  apps = {
    desktop-remote-node = {
      type = "app";
      program = lib.getExe desktopRemoteNodeApp;
      inherit (desktopRemoteNodeApp) meta;
    };
    remote-e2e = {
      type = "app";
      program = lib.getExe remoteE2eApp;
      inherit (remoteE2eApp) meta;
    };
  };
}
