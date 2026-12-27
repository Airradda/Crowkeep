{
  description = "Crowkeep tools for Grayjay Desktop subscriptions and history";
  inputs.nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst";
  outputs =
    { self, nixpkgs }:
    {
      packages = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
        system:
        let
          tools = nixpkgs.legacyPackages.${system}.callPackage ./. { };
        in
        {
          inherit (tools) grayjay-mgr grayjay-history-collector;
        }
      );
      checks = self.packages;
      nixosModules.grayjay = import ./module.nix;
    };
}
