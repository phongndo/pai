{
  stdenv,
  odin,
  sqlite,
  lib,
}:
stdenv.mkDerivation {
  pname = "pai";
  version = "0.1.0";
  src = ../src;
  nativeBuildInputs = [ odin ];
  buildPhase = ''
    odin build . -out:pai -o:speed -define:STATIC_SQLITE=true \
      -extra-linker-flags:"${lib.getLib sqlite}/lib/libsqlite3.a"
  '';
  installPhase = ''
    install -Dm755 pai $out/bin/pai
  '';
  meta.mainProgram = "pai";
}
