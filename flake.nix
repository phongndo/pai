{
  description = "Pai – local coding agent sessions over native drivers and ACP";
  # nix develop looks up Bash through the input named nixpkgs on every host.
  # Keep that input usable on Intel Macs, where /bin/bash is still 3.2.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
  inputs.unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  outputs = inputs: import ./nix inputs;
}
