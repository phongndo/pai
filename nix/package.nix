{
  stdenv,
  odin,
  sqlite,
  lib,
  glibc,
}:
let
  linkFlags =
    "${lib.getLib sqlite}/lib/libsqlite3.a"
    + lib.optionalString stdenv.hostPlatform.isLinux " -static -L${glibc.static}/lib -lm";
in
stdenv.mkDerivation {
  pname = "pai";
  version = "0.1.0";
  src = ../src;
  nativeBuildInputs = [ odin ];
  buildPhase = ''
    odin build . -out:pai -o:speed -define:STATIC_SQLITE=true \
      -extra-linker-flags:"${linkFlags}"
  '';
  installPhase = ''
    install -Dm755 pai $out/bin/pai
    install -Dm644 ${../skills/pai/SKILL.md} $out/share/pai/skills/pai/SKILL.md
  '';
  meta.mainProgram = "pai";
}
