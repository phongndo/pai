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
            # 26.05 still supports Intel Macs. Its LLVM 18 runtime fails against
            # the pinned Apple SDK, so build Odin with the default LLVM instead.
            intel.legacyPackages.${system}.extend (
              _: prev: {
                odin = prev.odin.override { llvmPackages_18 = prev.llvmPackages; };
              }
            )
          else
            nixpkgs.legacyPackages.${system}
        )
      );

  package = pkgs: pkgs.callPackage ./package.nix { };
in
{
  packages = each (pkgs: {
    default = package pkgs;
    pai = package pkgs;
  });
  checks = each (pkgs: {
    build = package pkgs;
    tests = pkgs.runCommand "pai-tests" { nativeBuildInputs = [ pkgs.python3 ]; } ''
      export HOME=$TMPDIR
      python3 ${../tests}/test.py ${package pkgs}/bin/pai
      touch $out
    '';
  });
  devShells = each (pkgs: {
    default = pkgs.mkShell {
      packages = with pkgs; [
        odin
        ols
        sqlite
        python3
        nixfmt
      ];
    };
  });
  formatter = each (pkgs: pkgs.nixfmt);
}
