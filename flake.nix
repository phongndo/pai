{
  description = "Pai – local ACP sessions";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  outputs = { nixpkgs, ... }: import ./nix nixpkgs;
}
