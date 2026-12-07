# logos-core-mobile-demo: standalone Android & iOS Logos Core demo apps plus
# Desktop Remote-Node companion tools for remote operation over `logos.remote.tls-tcp`
# (`logos-core-nim v0.6.0` Track A in-process remote transport, G125 (b)).
#
# Every input resolves to a pinned GitHub revision — zero local paths enter `flake.lock`.
# The Android SDK and NDK come from `logos-sdk-common`'s `android` outputs alone.
#
# Outputs:
# - Shared (x86_64-linux, aarch64-darwin):
#     packages: `demo-tools`, `demo-module-src`, `remote-tools`, `desktop-remote-node`, `remote-e2e`
#     apps:     `desktop-remote-node`, `remote-e2e`
# - Android (x86_64-linux):
#     packages: `demo-android-x86_64`, `demo-android-arm64`
#     apps:     `demo-android`
# - iOS (aarch64-darwin):
#     packages: `demo-ios-kit`, `build-ios-demo`
#     apps:     `build-ios-demo`
{
  description = "logos-core-mobile-demo: Logos Core on Android and iOS + Desktop Remote-Node companion (demo)";

  inputs = {
    logos-sdk-common.url = "github:logos-co/logos-sdk-common/v0.1.11";
    logos-sdk-nim = {
      url = "github:logos-co/logos-sdk-nim/v0.2.12";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
    };
    logos-core-nim = {
      url = "github:logos-co/logos-core-nim/v0.6.0";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
    };
    logosd-nim = {
      url = "github:logos-co/logosd-nim/ca32ede0071c9f0e7582420342bc406aac7e0b98";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
    };
    logos-sdk-rust = {
      url = "github:logos-co/logos-sdk-rust/v0.1.5";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logosd-nim.follows = "logosd-nim";
    };
    logos-sdk-cpp = {
      url = "github:logos-co/logos-sdk-cpp/v0.1.4";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
    };
    logos-storage-mobile = {
      url = "github:dlipicar/logos-storage-nim/0f294a16256efaea2ad9e97015eb0efbba346fe1?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
    };
    logos-delivery-mobile = {
      url = "github:dlipicar/logos-delivery/3a9c90abb62211ff7c400ee042d0558abf2e40e2?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
    };
    logos-rln-mobile = {
      url = "github:dlipicar/logos-rln-modules/b6776afe52e1e184c8f08f39a47f84529dad2fd0?dir=logos-rln-module/logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-rust.follows = "logos-sdk-rust";
    };
    openmetrics-mobile = {
      url = "github:dlipicar/openmetrics-module/17ac4ffde988a30eaaeb58fac7997c2b5d5b7d1d?dir=logos_module";
      inputs.logos-sdk-common.follows = "logos-sdk-common";
      inputs.logos-sdk-common-core.follows = "logos-sdk-common";
      inputs.logos-sdk-common-daemon.follows = "logos-sdk-common";
      inputs.logos-sdk-nim.follows = "logos-sdk-nim";
      inputs.logos-sdk-nim-core.follows = "logos-sdk-nim";
      inputs.logos-core-nim.follows = "logos-core-nim";
      inputs.logosd-nim.follows = "logosd-nim";
      inputs.logos-sdk-cpp.follows = "logos-sdk-cpp";
    };
    nixpkgs.follows = "logos-sdk-common/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      logos-sdk-common,
      logos-sdk-nim,
      logos-core-nim,
      logosd-nim,
      logos-sdk-rust,
      logos-sdk-cpp,
      logos-storage-mobile,
      logos-delivery-mobile,
      logos-rln-mobile,
      openmetrics-mobile,
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
      demoCommonFor =
        system:
        import ./nix/demo-common.nix {
          inherit
            system
            logos-sdk-common
            logos-sdk-nim
            logos-core-nim
            logosd-nim
            logos-storage-mobile
            logos-delivery-mobile
            logos-rln-mobile
            openmetrics-mobile
            ;
        };
      remoteFor =
        dc:
        import ./nix/remote.nix {
          inherit dc logos-core-nim;
        };
      demoAndroidFor =
        system: dc:
        if system == "x86_64-linux" then
          import ./nix/demo-android.nix {
            inherit
              dc
              logos-core-nim
              logos-storage-mobile
              logos-delivery-mobile
              logos-rln-mobile
              openmetrics-mobile
              ;
          }
        else
          {
            packages = { };
            apps = { };
          };
      demoIosFor =
        system: dc:
        if system == "aarch64-darwin" then
          import ./nix/demo-ios.nix {
            inherit
              dc
              logos-core-nim
              logos-storage-mobile
              logos-delivery-mobile
              logos-rln-mobile
              openmetrics-mobile
              ;
          }
        else
          {
            packages = { };
            apps = { };
          };
    in
    {
      packages = lib.genAttrs systems (
        system:
        let
          dc = demoCommonFor system;
          rm = remoteFor dc;
          da = demoAndroidFor system dc;
          di = demoIosFor system dc;
        in
        {
          demo-tools = dc.demoTools;
          demo-module-src = dc.demoModuleSrc;
        }
        // rm.packages
        // da.packages
        // di.packages
      );

      apps = lib.genAttrs systems (
        system:
        let
          dc = demoCommonFor system;
          rm = remoteFor dc;
          da = demoAndroidFor system dc;
          di = demoIosFor system dc;
        in
        rm.apps // da.apps // di.apps
      );
    };
}
