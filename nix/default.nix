{ nixpkgs, intel, ... }:
let
  each =
    f:
    nixpkgs.lib.genAttrs
      [
        "aarch64-darwin"
        "x86_64-darwin"
        "x86_64-linux"
        "aarch64-linux"
      ]
      (
        system:
        f (
          if system == "x86_64-darwin" then
            # Keep the Intel SDK and LLVM from 26.05, but use the same
            # pinned Odin compiler and formatter on every architecture.
            intel.legacyPackages.${system}.extend (
              final: prev: {
                ols = prev.callPackage (nixpkgs + "/pkgs/by-name/ol/ols/package.nix") { inherit (final) odin; };
                odin = prev.callPackage (nixpkgs + "/pkgs/by-name/od/odin/package.nix") { };
              }
            )
          else
            nixpkgs.legacyPackages.${system}
        )
      );

  testPython = pkgs: pkgs.python3.withPackages (p: [ p.jsonschema ]);
  hasRelease = builtins.pathExists ./release.json;
  binary = pkgs: pkgs.callPackage ./binary.nix { };
  package = pkgs: pkgs.callPackage ./package.nix { };
in
{
  overlays.default = final: _prev: {
    pai = if hasRelease then binary final else package final;
    pai-source = package final;
  };
  packages = each (
    pkgs:
    {
      default = package pkgs;
      pai = package pkgs;
    }
    // nixpkgs.lib.optionalAttrs hasRelease { pai-bin = binary pkgs; }
  );
  checks = each (pkgs: {
    build = package pkgs;
    unit = pkgs.runCommandCC "pai-unit" { nativeBuildInputs = [ pkgs.odin ]; } ''
      odin test ${(package pkgs).src}/src -out:$TMPDIR/pai-test \
        -extra-linker-flags:"-L${pkgs.lib.getLib pkgs.sqlite}/lib"
      touch $out
    '';
    format = pkgs.runCommand "pai-format" { nativeBuildInputs = [ pkgs.ols ]; } ''
      cp -R ${../src} src
      chmod -R u+w src
      odinfmt src -w
      diff -ru ${../src} src
      touch $out
    '';
    tests =
      pkgs.runCommand "pai-tests"
        {
          nativeBuildInputs = [
            (testPython pkgs)
            pkgs.zsh
          ];
        }
        ''
          export HOME=$TMPDIR
          python3 ${../tests}/test.py ${package pkgs}/bin/pai
          touch $out
        '';
  });
  devShells = each (pkgs: {
    default = pkgs.mkShell {
      UV_PYTHON = "${pkgs.python3}/bin/python3";
      packages = with pkgs; [
        odin
        ols
        sqlite
        python3
        uv
        zsh
        nixfmt
      ];
    };
  });
  formatter = each (pkgs: pkgs.nixfmt);
}
