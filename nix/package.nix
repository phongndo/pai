{
  stdenv,
  odin,
  sqlite,
  glibc,
  lib,
}:
let
  # Pai needs the SQL engine and WAL, without Nixpkgs' optional FTS,
  # geospatial or other extensions. Keep secure deletion enabled.
  smallSQLite = sqlite.overrideAttrs (old: {
    env = old.env // {
      NIX_CFLAGS_COMPILE = "-Os -ffunction-sections -fdata-sections -DSQLITE_SECURE_DELETE -DSQLITE_OMIT_LOAD_EXTENSION";
    };
  });
in
stdenv.mkDerivation {
  pname = "pai";
  version = "0.1.0";
  src = ../src;
  nativeBuildInputs = [ odin ];
  # The Nix SDK omits the macOS SQLite stub. Use the pinned library's
  # symbol table at link time and Apple's system install name at runtime.
  buildPhase =
    if stdenv.hostPlatform.isDarwin then
      ''
        cp ${lib.getLib sqlite}/lib/libsqlite3.dylib libsqlite3.dylib
        chmod u+w libsqlite3.dylib
        install_name_tool -id /usr/lib/libsqlite3.dylib libsqlite3.dylib
        odin build . -out:pai -o:size -extra-linker-flags:"-L$PWD -Wl,-x"
      ''
    else
      ''
        odin build . -out:pai -o:size -define:STATIC_SQLITE=true \
          -extra-linker-flags:"${lib.getLib smallSQLite}/lib/libsqlite3.a -static -Wl,-s,--gc-sections -L${glibc.static}/lib -lm"
      '';
  installPhase = ''
    install -Dm755 pai $out/bin/pai
    install -Dm644 ${../skills/pai/SKILL.md} $out/share/pai/skills/pai/SKILL.md
  '';
  meta.mainProgram = "pai";
}
