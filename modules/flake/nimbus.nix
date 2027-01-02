{ inputs, ... }:
{
  flake-file.inputs.nimbus = {
    url = "github:kclejeune/nimbus/v0.10.2";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  perSystem =
    { pkgs, system, ... }:
    {
      hostedPublicPackages.nimbus = inputs.nimbus.packages.${system}.default;

      packages.nimbus-deploy = pkgs.writeShellApplication {
        name = "nimbus-deploy";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.nodejs_24
        ];
        text = ''
          if (( $# > 1 )) || [[ $# == 1 && $1 != --deploy && $1 != --check ]]; then
            echo 'usage: tofu output -json nimbus | nimbus-deploy [--check | --deploy]' >&2
            exit 2
          fi

          work=$(mktemp -d)
          trap 'rm -rf "$work"' EXIT
          cd "$work"
          cp -R ${inputs.nimbus}/web/. .
          chmod -R u+w .
          # Keep operator and backend credentials out of local tools.
          clean=(env -i HOME="$work" PATH="$PATH" WRANGLER_SEND_METRICS=false)
          "''${clean[@]}" node ${../../opentofu/nimbus/render.mjs} > wrangler.local.jsonc
          if (( $# == 0 )); then
            cat wrangler.local.jsonc
            exit
          fi
          "''${clean[@]}" npm ci --include=dev --no-audit --no-fund
          if [[ $1 == --check ]]; then
            "''${clean[@]}" npm run build
            "''${clean[@]}" npm run migrate:local
            "''${clean[@]}" node_modules/.bin/wrangler deploy --dry-run --config=wrangler.local.jsonc
          else
            # Upstream's aggregate deploy also replaces shared zone WAF rules.
            "''${clean[@]}" bash -eu -c '
              read -r CLOUDFLARE_API_TOKEN
              export CLOUDFLARE_API_TOKEN
              exec npm run deploy:worker
            ' <<< "''${CLOUDFLARE_API_TOKEN:?Set a scoped Worker deployment token}"
          fi
        '';
      };
    };
}
