# OpenCL driver for the amd64 Immich v4.0.1-openvino image, not a host ICD.
{
  pkgs,
  nativeClient,
  nativeSource,
}:
let
  inherit (pkgs) fetchurl lib;
  # Use the image's libstdc++, not a second C++ runtime loaded into OpenVINO.
  stdenv = pkgs.gcc15Stdenv;
  runtime = fetchurl {
    name = "neo.tar.gz";
    url = "https://codeload.github.com/intel/compute-runtime/tar.gz/dfa6faf3d866ea6a22b70df5a7bd2a507aa457bd";
    sha256 = "6a55e1f4dfde00c4c2757ac7bd6545a9e6267808dc927909f4a668c636a9474a";
  };
  gmm = fetchurl {
    name = "gmm.tar.gz";
    url = "https://codeload.github.com/intel/gmmlib/tar.gz/0246660b2ade17afc1c9c4c510368fa649ca809f";
    sha256 = "565ec58aec35d19aff3a89aa040e48814c19f69a3905f0306da00881827c5b53";
  };
  igc =
    lib.mapAttrsToList
      (
        component: sha256:
        fetchurl {
          inherit sha256;
          name = "${component}.deb";
          url = "https://github.com/intel/intel-graphics-compiler/releases/download/v2.41.5/intel-igc-${component}_2.41.5+22716_amd64.deb";
        }
      )
      {
        core-devel = "7846c7acbea805cb4d5c0684f54cecfd4827aa34799ca7ffbd96991257d258b0";
        opencl-devel = "1a9d3e4a5beedf16d962bebce88f6838840a79aabf0ffca8c71e48d8fe714506";
        core-2 = "0a6e64a663ae65a0fa02d6912ae3b6b37cf85b90c21cc423fd9fef70aaf4f628";
        opencl-2 = "779e1b9e88098eb25711e9a8f67c2752665bad22f134aa40ed5649f6e1b87058";
      };
  client = "${nativeClient}/lib/libintel_media_virtio.so";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "intel-compute-runtime-i915-native";
  version = "26.35.39758.10";
  src = pkgs.applyPatches {
    name = "compute-runtime-i915-native-source-${finalAttrs.version}";
    src = runtime;
    patches = [ ./patches/compute-runtime-i915-native.patch ];
  };

  nativeBuildInputs = with pkgs; [
    cmake
    ninja
    pkg-config
    patchelf
    python3
    xz
    zstd
  ];

  # NEO supplies its own _FORTIFY_SOURCE in Release builds.
  hardeningDisable = [ "fortify" ];
  preConfigure = ''
    # Keep GMM outside NEO's recursive CMake source discovery.
    mkdir ../gmm
    tar -xzf ${gmm} --strip-components=1 -C ../gmm
    cmake -GNinja -S ../gmm -B ../gmm-build -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX="$PWD/../gmm-prefix" -DCMAKE_INSTALL_LIBDIR=lib \
      -DRUN_TEST_SUITE=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    ninja -C ../gmm-build -j"$NIX_BUILD_CORES" install

    # ocloc needs Intel's compiler to generate built-ins. Keep its dependencies
    # local to that tool's search directory; the image supplies IGC and GMM.
    for deb in ${lib.escapeShellArgs igc}; do
      data=$(ar t "$deb" | grep '^data.tar\.')
      ar p "$deb" "$data" > "$data"
      tar -xf "$data"
      rm "$data"
    done
    igc="$PWD/usr/local"
    substituteInPlace "$igc/lib/pkgconfig/igc-opencl.pc" \
      --replace-fail 'prefix=/usr/local' "prefix=$igc"
    ln -s ${stdenv.cc.libc}/lib/{libm.so.6,libpthread.so.0,libdl.so.2,librt.so.1,libc.so.6} \
      ${stdenv.cc.cc.lib}/lib/{libstdc++.so.6,libgcc_s.so.1} \
      ${lib.getLib pkgs.zlib}/lib/libz.so.1 ${lib.getLib pkgs.zstd}/lib/libzstd.so.1 "$igc/lib/"
    cmakeFlagsArray+=("-DIGC_DIR=$igc" "-DGMM_DIR=$PWD/../gmm-prefix")
  '';
  cmakeFlags = [
    "-GNinja"
    "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"
    "-DNEO_BUILD_WITH_OCL=ON"
    "-DBUILD_WITH_L0=OFF"
    "-DDISABLE_LIBVA=ON"
    "-DSKIP_UNIT_TESTS=ON"
    "-DNEO_DISABLE_LD_GOLD=ON"
    "-DNEO_DISABLE_LTO=ON"
    "-DNEO_VERSION_BUILD=39758"
    "-DNEO_VERSION_HOTFIX=10"
    "-DINTEL_VIRTIO_MESA_SOURCE=${nativeSource}"
    "-DINTEL_VIRTIO_LIBRARY=${client}"
    "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,defs"
  ];
  buildPhase = ''
    runHook preBuild
    ninja -j"$NIX_BUILD_CORES" igdrcl_dll
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    install -Dm755 -t "$out/lib" bin/libigdrcl.so ${client} ${lib.getLib pkgs.libdrm}/lib/libdrm.so.2
    runHook postInstall
  '';

  # Keep the two private dependencies beside the ICD, not in a loader override.
  postFixup = ''
    for so in "$out"/lib/*; do
      patchelf --set-rpath '$ORIGIN' "$so"
      patchelf --print-needed "$so" | while read -r dep; do
        case "$dep" in
          libintel_media_virtio.so|libdrm.so.2|libigdgmm.so.12|libstdc++.so.6|libgcc_s.so.1|libm.so.6|libc.so.6|libdl.so.2|libpthread.so.0|librt.so.1|ld-linux-x86-64.so.2) ;;
          *) echo "Unexpected dependency: $so: $dep" >&2; exit 1 ;;
        esac
      done
    done
    patchelf --print-needed "$out/lib/libigdrcl.so" | grep -Fx libintel_media_virtio.so
    # The image exports libstdc++ symbols through GLIBCXX_3.4.33.
    nm -D -P --undefined-only "$out"/lib/* | awk '$2 == "U" {print $1}' > imports
    for max in GLIBC_2.38 GLIBCXX_3.4.33 CXXABI_1.3.15; do
      actual=$(grep -oE "''${max%_*}_[0-9.]+" imports | sort -V | tail -1)
      echo "Required: $actual, supported through $max"
      printf '%s\n%s\n' "$actual" "$max" | sort -V -C
    done
  '';
  allowedReferences = [ ];
  meta.platforms = [ "x86_64-linux" ];
})
