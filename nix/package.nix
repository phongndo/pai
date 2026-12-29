{
  stdenv,
  odin,
  sqlite,
  glibc,
  lib,
}:
let
  vet = "-vet -vet-packages:pai -vet-unused-procedures -vet-nil-deref -vet-uninitialized -vet-tabs -warnings-as-errors";

  # Pai needs the SQL engine and WAL, without Nixpkgs' optional FTS,
  # geospatial or other extensions. Keep secure deletion enabled.
  smallSQLite = sqlite.overrideAttrs (
    old:
    let
      # Remove only the optional features we measured. Preserve other
      # compiler flags, including defaults added by future nixpkgs updates.
      optional = lib.splitString " " "COLUMN_METADATA DBSTAT_VTAB JSON1 FTS3 FTS3_PARENTHESIS FTS3_TOKENIZER FTS4 FTS5 GEOPOLY MATH_FUNCTIONS PERCENTILE PREUPDATE_HOOK RBU RTREE SESSION STMT_SCANSTATUS UNLOCK_NOTIFY";
      excluded = [ "-DSQLITE_SOUNDEX" ] ++ map (name: "-DSQLITE_ENABLE_${name}") optional;
      flags = lib.splitString " " (old.env.NIX_CFLAGS_COMPILE or "");
    in
    {
      # Build only the patched static archive. Avoid the SQLite shell,
      # Tcl extension, docs and upstream mdevtest matrix on each CI runner.
      # Pai runs its full database and recovery suite against the linked binary.
      outputs = [ "out" ];
      separateDebugInfo = false;
      buildFlags = [ "libsqlite3.a" ];
      doCheck = false;
      installPhase = "install -Dm644 libsqlite3.a $out/lib/libsqlite3.a";
      env = old.env // {
        NIX_CFLAGS_COMPILE =
          lib.concatStringsSep " " (lib.subtractLists excluded flags)
          + " -Os -ffunction-sections -fdata-sections -DSQLITE_OMIT_LOAD_EXTENSION";
      };
    }
  );
in
stdenv.mkDerivation {
  pname = "pai";
  version = "0.8.1";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../src
      ../skills/pai/SKILL.md
    ];
  };
  postUnpack = "sourceRoot=$sourceRoot/src";
  nativeBuildInputs = [ odin ];
  passthru.compiler = odin;
  # Keep diagnostic filenames without storing build directories or a
  # runtime reference to the compiler's standard library.
  # The Nix SDK omits the macOS SQLite stub. Use the pinned library's
  # symbol table at link time and Apple's system install name at runtime.
  # Drop unused framework imports to keep Foundation off the CLI startup path.
  buildPhase =
    if stdenv.hostPlatform.isDarwin then
      ''
        cp ${lib.getLib sqlite}/lib/libsqlite3.dylib libsqlite3.dylib
        chmod u+w libsqlite3.dylib
        install_name_tool -id /usr/lib/libsqlite3.dylib libsqlite3.dylib
        odin build . ${vet} -out:pai -o:size -source-code-locations:filename -extra-linker-flags:"-L$PWD -Wl,-x,-dead_strip_dylibs"
      ''
    else
      ''
        odin build . ${vet} -out:pai -o:size -source-code-locations:filename -define:STATIC_SQLITE=true \
          -extra-linker-flags:"${lib.getLib smallSQLite}/lib/libsqlite3.a -static -Wl,-s,--gc-sections -L${glibc.static}/lib -lm"
      '';
  installPhase = ''
    install -Dm755 pai $out/bin/pai
    install -Dm644 ${../skills/pai/SKILL.md} $out/share/pai/skills/pai/SKILL.md
  '';
  meta = {
    description = "Dispatch and coordinate native coding agents and ACP sessions";
    homepage = "https://github.com/phongndo/pai";
    license = lib.licenses.mit;
    mainProgram = "pai";
  };
}
