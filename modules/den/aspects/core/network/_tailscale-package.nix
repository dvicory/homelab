{ pkgs, lib }:
pkgs.tailscale.overrideAttrs (
  final: old:
  let
    version = "1.106.5";
  in
  assert lib.assertMsg (lib.versionAtLeast version old.version)
    "Tailscale ${old.version} supersedes the ${version} release override; remove the release override and refresh its dependency patch.";
  {
    inherit version;
    src = pkgs.fetchFromGitHub {
      owner = "tailscale";
      repo = "tailscale";
      tag = "v${final.version}";
      hash = "sha256-A8aF0VnBCGVS4tUPtZhesNIFZhhA/Yy6vyNmVWJBV3I=";
    };
    # Keep actual Go symbols available to the binary auditor.
    ldflags = lib.remove "-s" old.ldflags;
    dontStrip = true;
    # Update sftp and x/net; x/net requires x/crypto v0.60.0.
    patches = (old.patches or [ ]) ++ [ ./tailscale-go-security.patch ];
    vendorHash = "sha256-bF02hiVzodD5x/NB17NOCsTNStF8h5tbXeaZEPd0GfQ=";
  }
)
