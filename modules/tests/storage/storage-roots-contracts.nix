# Check access ACLs and inherited ACLs independently: `d:g::` is not `g::`.
{
  lib,
  ...
}:
let
  aclOf = (import ../../den/aspects/services/_storage-roots.nix { inherit lib; }).aclOf;
  isCanonicalPath = import ../../den/aspects/services/_storage-path.nix { inherit lib; };

  entries = root: lib.splitString "," (aclOf root);
  private = entries { mode = "0700"; };
  shared = entries {
    mode = "2750";
    access = [
      {
        group = "wheel";
        access = "rwx";
      }
    ];
  };
  ungrouped = entries { mode = "755"; };

  contains = acl: lib.all (entry: builtins.elem entry acl);

  assertions = {
    "canonical absolute paths are accepted" = builtins.all isCanonicalPath [
      "/srv/media"
      "/mnt/storage-clear/media1"
    ];
    "ambiguous roots are rejected" = builtins.all (path: !isCanonicalPath path) [
      "/"
      "srv/media"
      "/srv//media"
      "/srv/media/"
      "/srv/./media"
      "/srv/media/../other"
    ];

    "private root keeps group access closed" = contains private [
      "g::---"
      "m::---"
      "d:g::---"
      "d:m::---"
    ];
    "private root grants nothing to an undeclared group" =
      !lib.any (entry: builtins.match "(d:)?g:[^:]+:.*" entry != null) private;

    "named group can write without widening the owning group's permissions" = contains shared [
      "g::r-x"
      "g:wheel:rwx"
      "m::rwx"
      "d:g::r-x"
      "d:g:wheel:rwx"
      "d:m::rwx"
    ];
    "three-digit modes preserve group access" = contains ungrouped [
      "g::r-x"
      "d:g::r-x"
    ];
    "no generated entry is empty" = lib.all (entry: entry != "" && !(lib.hasSuffix ":" entry)) (
      private ++ shared ++ ungrouped
    );
  };

  failures = builtins.attrNames (lib.filterAttrs (_: passed: !passed) assertions);
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.storage-roots-contracts =
        assert lib.assertMsg (
          failures == [ ]
        ) "Storage root ACL failures: ${lib.concatStringsSep ", " failures}";
        pkgs.writeText "storage-roots-contracts" "ok\n";
    };
}
