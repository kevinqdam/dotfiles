{
  description = "Kevin's Nix-Darwin System Flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    
    darwin = {
      url = "github:LnL7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-homebrew.url = "github:zhaofengli-wip/nix-homebrew";

    homebrew-infinitary-labs-tap = {
      url = "github:infinitary-labs/homebrew-tap";
      flake = false;
    };
  };

  outputs = inputs@{ self, nixpkgs, darwin, home-manager, nix-homebrew, homebrew-infinitary-labs-tap }:
  let
    username = "kevindam";
    system = "aarch64-darwin";
    pkgs = import nixpkgs { inherit system; };
  in {
    darwinConfigurations."macbook" = darwin.lib.darwinSystem {
      inherit system;
      modules = [
        ./darwin-configuration.nix
        home-manager.darwinModules.home-manager
        {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.backupFileExtension = "backup";
          home-manager.users.${username} = import ./home.nix;
        }
        nix-homebrew.darwinModules.nix-homebrew
        {
          nix-homebrew = {
            enable = true;
            # The captain's Intel Homebrew tree is outside this managed system.
            enableRosetta = false;
            user = username;
            autoMigrate = true;
            mutableTaps = false;
            taps = {
              "infinitary-labs/homebrew-tap" = homebrew-infinitary-labs-tap;
            };
            trust = {
              casks = [
                "infinitary-labs/tap/infinitary"
              ];
            };
          };
        }
      ];
    };
    
    darwinPackages = self.darwinConfigurations."macbook".pkgs;
  };
}
