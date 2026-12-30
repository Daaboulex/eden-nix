{
  description = "Eden Emulator - Nintendo Switch Emulator for NixOS";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    std = {
      url = "github:Daaboulex/nix-packaging-standard/release";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.git-hooks.follows = "git-hooks";
    };
  };

  outputs =
    inputs@{ flake-parts, self, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      imports = [
        inputs.std.flakeModules.base
        {
          perSystem.std.option-reference = {
            "NixOS module" = ./module.nix;
          };
        }
      ];

      flake.overlays =
        let
          fixes = ./overlays;
          fixOverlays = map (name: (import (fixes + "/${name}")).overlay) (
            builtins.filter (inputs.nixpkgs.lib.hasSuffix ".nix") (
              builtins.attrNames (if builtins.pathExists fixes then builtins.readDir fixes else { })
            )
          );
        in
        {
          default = inputs.nixpkgs.lib.composeManyExtensions ([ self.overlays.probe ] ++ fixOverlays);
          probe = final: _prev: {
            eden = final.callPackage ./package.nix {
              deps = import ./deps { pkgs = final; };
            };
          };
        };
      flake.nixosModules.default = import ./module.nix;

      perSystem =
        {
          config,
          lib,
          system,
          pkgs,
          self',
          ...
        }:
        {
          packages.eden = (pkgs.appendOverlays [ self.overlays.default ]).eden;
          packages.default = self'.packages.eden;

          # Upstream's own manifest, vendored verbatim: its git shas are not words.
          pre-commit.settings.hooks.typos.excludes = [ "^deps/cpmfile\\.json$" ];

          # `nix develop` — build + lint shell. Overrides the standard's
          # lint-only default to add Eden's C++ build toolchain. mkDevShell
          # carries the hooks, with the dev-state pins ahead of their install.
          devShells.default = lib.mkForce (
            inputs.std.lib.mkDevShell { inherit pkgs config; } {
              inputsFrom = [ self'.packages.eden ];
              packages = with pkgs; [
                cmake
                ninja
                ccache
                nil
              ];
            }
          );

          # `nix develop .#android` — Android APK build environment. Uses a
          # separate nixpkgs import that accepts the (unfree) Android SDK
          # licenses, so the main package/dev shells stay free.
          devShells.android =
            let
              androidPkgs = import inputs.nixpkgs {
                localSystem.system = system;
                config = {
                  android_sdk.accept_license = true;
                  allowUnfree = true;
                };
              };
              android = lib.importJSON ./deps/android.json;
              buildToolsVersion = "35.0.0";
              androidComposition = androidPkgs.androidenv.composeAndroidPackages {
                buildToolsVersions = [ buildToolsVersion ];
                platformVersions = [ "36" ];
                cmakeVersions = [ android.cmake ];
                abiVersions = [ "arm64-v8a" ];
                includeNDK = true;
                ndkVersion = android.ndk;
              };
              androidSdk = androidComposition.androidsdk;
            in
            androidPkgs.mkShell {
              packages = with androidPkgs; [
                androidSdk
                androidPkgs."jdk${android.jdk}"
                git
                cacert
                ninja
                pkg-config
                glslang
                openssl
              ];

              GRADLE_OPTS = "-Dorg.gradle.project.android.aapt2FromMavenOverride=${androidSdk}/libexec/android-sdk/build-tools/${buildToolsVersion}/aapt2";

              shellHook = inputs.std.lib.devStateHook + ''
                # Create a mutable copy of the Android SDK so Gradle can install
                # additional components (platform revisions, etc.) at runtime
                export GRADLE_USER_HOME="$DEVSHELL_STATE/gradle"
                export ANDROID_USER_HOME="$DEVSHELL_STATE/android"
                export ANDROID_SDK_MUTABLE="$DEVSHELL_STATE/android-sdk"
                if ! grep -qsxF "${androidSdk}" "$ANDROID_SDK_MUTABLE/.copied-from"; then
                  echo "Copying the Android SDK to $ANDROID_SDK_MUTABLE..."
                  mkdir -p "$ANDROID_SDK_MUTABLE"
                  chmod -R u+w "$ANDROID_SDK_MUTABLE"
                  rm -rf "$ANDROID_SDK_MUTABLE"
                  mkdir "$ANDROID_SDK_MUTABLE"
                  cp -r ${androidSdk}/libexec/android-sdk/* "$ANDROID_SDK_MUTABLE/" &&
                    chmod -R u+w "$ANDROID_SDK_MUTABLE" &&
                    echo "${androidSdk}" >"$ANDROID_SDK_MUTABLE/.copied-from"
                fi

                export ANDROID_HOME="$ANDROID_SDK_MUTABLE"
                export ANDROID_SDK_ROOT="$ANDROID_SDK_MUTABLE"
                export ANDROID_NDK_ROOT="$ANDROID_SDK_MUTABLE/ndk-bundle"
                export PATH="${androidSdk}/libexec/android-sdk/cmake/${android.cmake}/bin:$PATH"

                echo "Eden Android DevShell activated!"
                echo "   ANDROID_HOME=$ANDROID_HOME"
                echo ""
                echo "To build the APK:"
                echo "   cd src/android && ./gradlew assembleRelease"
              '';
            };

          checks.module-eval-nixos = inputs.std.lib.nixosModuleCheck {
            inherit (inputs) nixpkgs;
            inherit system;
            overlays = [ self.overlays.default ];
            module = ./module.nix;
            config.programs.eden.enable = true;
          };

          std.vm.controllers = {
            usb = true;
            emulate = true;
            nodes.machine = {
              imports = [ self.nixosModules.default ];
              programs.eden = {
                enable = true;
                package = self'.packages.eden;
              };
              services.getty.autologinUser = "alice";
              users.users.alice.isNormalUser = true;
            };
            testScript = ''
              machine.wait_until_succeeds("loginctl list-sessions | grep alice")
              for name, vendor, product in [
                  ("Switch Pro Controller", "057e", "2009"),
                  ("DualSense", "054c", "0ce6"),
                  ("DualShock 4", "054c", "09cc"),
              ]:
                  with subtest(f"the user opens a {name}, whose motion sensors Eden reads through it"):
                      controller = usb.plug(vendor, product, name)
                      assert usb.opens("alice", controller.hidraw), controller

              with subtest("a device that is no controller stays closed"):
                  assert not usb.opens("alice", usb.plug("0fd9", "ffff").hidraw)
            '';
          };

          checks.gui-starts-bare = inputs.std.lib.guiStartsBare {
            inherit pkgs;
            app = self'.packages.eden;
            absent = { };
          };
        };
    };
}
