{
  stdenv,
  odin,
  sqlite,
  glibc,
  lib,
}:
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
        odin build . -out:pai -o:size -extra-linker-flags:"-L$PWD"
      ''
    else
      ''
        odin build . -out:pai -o:size -define:STATIC_SQLITE=true \
          -extra-linker-flags:"${lib.getLib sqlite}/lib/libsqlite3.a -static -L${glibc.static}/lib -lm"
      '';
  installPhase = ''
    install -Dm755 pai $out/bin/pai
    install -Dm644 ${../skills/pai/SKILL.md} $out/share/pai/skills/pai/SKILL.md
  '';
  meta.mainProgram = "pai";
}
