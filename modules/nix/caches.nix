let
  # Pin Nimbus's public key only after an independent signed download succeeds.
  nimbusKey = null;
  useNimbus = nimbusKey != null;
  nixConfig = {
    extra-substituters = [
      "https://nix-community.cachix.org"
      (if useNimbus then "https://nix-cache.bzfx.net/homelab?priority=41" else "https://dvicory-homelab.cachix.org")
      "https://cache.numtide.com"
    ];

    extra-trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      (if useNimbus then nimbusKey else "dvicory-homelab.cachix.org-1:QqOtWxxrlmcq0ZPYM5C3H/SkF/DIYg39hHvyomTS3AY=")
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];
  };
in
assert !useNimbus || builtins.match "homelab:[A-Za-z0-9+/]{43}=" nimbusKey != null;
{
  flake-file.nixConfig = nixConfig;
  den.aspects.core.nix.os.nix.settings = nixConfig;
}
