{
  lib,
  stdenv,
  fetchFromGitea,
  deps,
  cmake,
  ninja,
  pkg-config,
  makeWrapper,
  qt6Packages,
  gtk3,
  gsettings-desktop-schemas,
  wrapGAppsHook3,
  vulkan-loader,
  glslang,
  boost,
  ffmpeg,
  fmt,
  gamemode,
  libopus,
  libusb1,
  libva,
  lz4,
  openssl,
  zlib,
  zstd,
  libzip,
  protobuf,
  alsa-lib,
  libpulseaudio,
  pipewire,
  dbus,
  libGL,
  libdrm,
  libxkbcommon,
  wayland,
  wayland-protocols,
  wayland-scanner,
  libdecor,
  udev,
  libx11,
  libxext,
  libxcursor,
  libxi,
  libxrandr,
  libxfixes,
  libxcb,
}:

let
  rev = "b0af49172778b3a99fde10f8d164c0a2b88e4b00";
  version = "0.2.1-unstable-2026-12-30";

  bundled = [
    "enet"
    "simpleini"
    "cubeb"
    "discord-rpc"
    "spirv-headers"
    "vulkan-memory-allocator"
    "gamemode"
    "quazip"
    "libusb"
    "hydrocarbon"
    "jacinth"
    "sdl3"
    "sirit"
    "reshade"
    "tzdb"
    "vulkan-headers"
    "vulkan-utility-libraries"
    "zbic"
  ]
  ++ lib.optional stdenv.hostPlatform.isx86_64 "xbyak"
  ++ lib.optional stdenv.hostPlatform.isAarch64 "oaknut";

  openedByName = [
    alsa-lib
    dbus
    gamemode
    libdecor
    libdrm
    libGL
    libpulseaudio
    libusb1
    libx11
    libxcb
    libxcursor
    libxext
    libxfixes
    libxi
    libxkbcommon
    libxrandr
    pipewire
    udev
    vulkan-loader
    wayland
  ];

  stage =
    key:
    let
      dep =
        deps.${key} or (throw "package.nix bundles ${key}, which upstream's cpmfile.json does not list");
    in
    "stageDep ${dep.archive} ${dep.cacheDir} ${lib.escapeShellArgs dep.patches}";
in
stdenv.mkDerivation {
  pname = "eden";
  inherit version;

  src = fetchFromGitea {
    domain = "git.eden-emu.dev";
    owner = "eden-emu";
    repo = "eden";
    inherit rev;
    hash = "sha256-uV3D6U0zvBbrRaDF/61ub0UePI3zmhuh3GvfVI8cnVA=";
    fetchSubmodules = true;
  };

  # why: qttools propagates nixpkgs' default openssl, which CMake would find before the package's own
  strictDeps = true;

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    qt6Packages.qttools
    qt6Packages.wrapQtAppsHook
    wrapGAppsHook3
    makeWrapper
    glslang
    protobuf
    wayland-scanner
  ];

  buildInputs = [
    # why: qtbase propagates nixpkgs' default openssl, and CMake takes the first one listed
    openssl

    qt6Packages.qtbase
    qt6Packages.qtcharts
    qt6Packages.qtmultimedia
    qt6Packages.qtwayland
    qt6Packages.qtwebengine

    # eden's Qt file dialog uses the GTK backend, which aborts without org.gtk.Settings.FileChooser
    gtk3
    gsettings-desktop-schemas

    vulkan-loader

    boost
    ffmpeg
    fmt
    libopus
    libusb1
    libva
    libzip
    lz4
    zlib
    zstd

    alsa-lib
    libpulseaudio
    pipewire

    dbus
    libGL
    libdrm
    libxkbcommon
    wayland
    wayland-protocols
    libdecor
    udev
    libx11
    libxext
    libxcursor
    libxi
    libxrandr
    libxfixes
    libxcb
  ];

  preConfigure = ''
    export CPM_SOURCE_CACHE=$PWD/.cache/cpm

    stageDep() {
      local archive=$1 dir=$CPM_SOURCE_CACHE/$2
      shift 2
      local unpacked
      unpacked=$(mktemp -d)
      tar -xf "$archive" -C "$unpacked"
      mapfile -t entries < <(find "$unpacked" -mindepth 1 -maxdepth 1)
      mkdir -p "$(dirname "$dir")"
      if [ "''${#entries[@]}" -eq 1 ] && [ -d "''${entries[0]}" ]; then
        mv "''${entries[0]}" "$dir"
      else
        mv "$unpacked" "$dir"
      fi
      chmod -R u+w "$dir"
      local key=none
      if [ "$#" -gt 0 ]; then
        for p in "$@"; do
          patch -d "$dir" -p1 -i "$PWD/$p"
        done
        key=$(cat "$@" | sha512sum | cut -d ' ' -f 1)
      fi
      printf '%s' "$key" > "$dir/.cpm_patch_key"
    }

    ${lib.concatMapStringsSep "\n" stage bundled}
  '';

  cmakeFlags = [
    "-DFETCHCONTENT_FULLY_DISCONNECTED=ON"
    "-DVulkanHeaders_FORCE_BUNDLED=ON"
    "-DYUZU_TESTS=OFF"
    "-DYUZU_BUILD_PRESET=generic"
    "-DENABLE_QT=ON"
    "-DENABLE_QT_TRANSLATION=ON"
    "-DYUZU_USE_QT_MULTIMEDIA=ON"
    "-DYUZU_USE_QT_WEB_ENGINE=ON"
    "-DYUZU_USE_BUNDLED_SDL3=OFF"
    "-DYUZU_USE_BUNDLED_FFMPEG=OFF"
    "-DENABLE_CUBEB=ON"
    "-DUSE_DISCORD_PRESENCE=ON"
    "-DENABLE_UPDATE_CHECKER=OFF"
    "-DENABLE_WEB_SERVICE=ON"
    # why: a newer compiler brings new warnings, and upstream's default turns each into an error
    "-DENABLE_WERROR=OFF"
  ];

  qtWrapperArgs = [
    "--prefix LD_LIBRARY_PATH : ${vulkan-loader}/lib"
  ];

  # why: cubeb, SDL and the GameMode client are linked in and open their libraries at run time, so the build drops those paths as unused
  postFixup = ''
    patchelf --add-rpath ${lib.makeLibraryPath openedByName} $out/bin/.eden-wrapped $out/bin/.eden-cli-wrapped
  '';

  dontWrapGApps = true;
  preFixup = ''
    qtWrapperArgs+=("''${gappsWrapperArgs[@]}")
  '';

  postInstall = ''
    install -Dm644 $src/dist/72-eden-input.rules $out/lib/udev/rules.d/72-eden-input.rules
    install -Dm644 $src/dist/dev.eden_emu.eden.desktop $out/share/applications/dev.eden_emu.eden.desktop
    install -Dm644 $src/dist/dev.eden_emu.eden.svg $out/share/icons/hicolor/scalable/apps/dev.eden_emu.eden.svg
    install -Dm644 $src/dist/dev.eden_emu.eden.metainfo.xml $out/share/metainfo/dev.eden_emu.eden.metainfo.xml
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    HOME=$TMPDIR $out/bin/eden-cli --version
    runHook postInstallCheck
  '';

  meta = with lib; {
    description = "Nintendo Switch Emulator (Eden community fork)";
    homepage = "https://eden-emu.dev";
    license = licenses.gpl3Plus;
    maintainers = [ ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "eden";
  };
}
