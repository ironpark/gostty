{
  description = "gostty: Ghostty's terminal core for Go, without cgo";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      forAllSystems =
        f:
        lib.genAttrs [
          "x86_64-linux"
          "aarch64-linux"
          "aarch64-darwin"
        ] (system: f nixpkgs.legacyPackages.${system});

      # The package itself is Go without cgo. The example terminal emulator
      # under examples/hypercat is an ebiten app, whose cgo build on Linux
      # wants the X11, GL and ALSA headers, and whose binaries open the same
      # libraries by name at run time.
      exampleLibraries =
        pkgs:
        lib.optionals pkgs.stdenv.hostPlatform.isLinux (
          with pkgs;
          [
            libGL
            libx11
            libxcursor
            libxi
            libxinerama
            libxrandr
            libxxf86vm
            alsa-lib
          ]
        );
    in
    {
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            # zig/build.zig.zon's minimum_zig_version: the Makefile's targets
            # generate the bindings and build the native libraries with it.
            zig
            go
            gopls
            gnumake
            # For the example's cgo build to find the headers below.
            pkg-config
          ];

          buildInputs = exampleLibraries pkgs;

          # The binaries go builds have no run path, so the shell lends the
          # example and its tests the libraries.
          LD_LIBRARY_PATH = lib.makeLibraryPath (exampleLibraries pkgs);
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
