{
  description = "Pai – local ACP sessions";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  inputs.intel.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
  outputs = inputs: import ./nix inputs;
}
