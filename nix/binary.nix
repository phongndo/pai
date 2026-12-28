{
  lib,
  stdenvNoCC,
  fetchurl,
}:
let
  release = lib.importJSON ./release.json;
  artifact = release.systems.${stdenvNoCC.hostPlatform.system};
in
stdenvNoCC.mkDerivation {
  pname = "pai";
  inherit (release) version;
  src = fetchurl { inherit (artifact) url sha256; };
  dontConfigure = true;
  dontBuild = true;
  dontFixup = true;
  installPhase = ''
    install -Dm755 pai $out/bin/pai
    install -Dm644 skills/pai/SKILL.md $out/share/pai/skills/pai/SKILL.md
    install -Dm644 -t $out/share/doc/pai LICENSE README.md
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    $out/bin/pai --version | grep -F '"version":"${release.version}"'
  '';
  meta = {
    description = "Dispatch and coordinate native coding agents and ACP sessions";
    homepage = "https://github.com/phongndo/pai";
    license = lib.licenses.mit;
    mainProgram = "pai";
    platforms = builtins.attrNames release.systems;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
