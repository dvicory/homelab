# Incus assigns the ordinary map. Only storage capabilities cross the
# boundary through raw.idmap; the lifecycle helper checks the full result.
#
# A declared capability GID is identity-mapped: guest GID 505 is host GID 505.
# That costs the ordinary shift exactly one host ID, because the guest's
# coordinate 505 no longer maps to `idmapBase + 505`.
#
#   idmapBase = 1000000, idmapSize = 65536, capability = 505
#
#   gid: { nsid = 0;   hostid = 1000000; range = 505;   }
#        { nsid = 505; hostid = 505;     range = 1;     }
#        { nsid = 506; hostid = 1000506; range = 65030; }
#
# Note which coordinate each bound lives in: cut points are guest-space, and the
# guest-space hole is the capability GID itself. Mixing the two is the mistake
# this module exists to make impossible.
{ lib }:
let
  row = nsid: hostid: range: {
    inherit nsid hostid range;
  };

  gidRows =
    idmapBase: idmapSize: capabilityGids:
    let
      walk =
        cursor: holes:
        if holes == [ ] then
          lib.optional (cursor < idmapSize) (row (cursor) (idmapBase + cursor) (idmapSize - cursor))
        else
          let
            gid = builtins.head holes;
            ordinary = lib.optional (gid > cursor) (row cursor (idmapBase + cursor) (gid - cursor));
            identity = row gid gid 1;
          in
          ordinary ++ [ identity ] ++ walk (gid + 1) (builtins.tail holes);
    in
    walk 0 capabilityGids;

  hostId =
    rows: nsid:
    let
      entry = lib.findFirst (row: nsid >= row.nsid && nsid < row.nsid + row.range) null rows;
    in
    if entry == null then
      throw "guest ID ${toString nsid} is outside the declared ID map"
    else
      entry.hostid + nsid - entry.nsid;
in
{
  plan =
    {
      idmapBase,
      idmapSize,
      capabilityGids ? [ ],
    }:
    let
      # Incus reserves the first 65536 IDs and allocates isolated guests
      # after them. Leave exactly one slot, at the retained files' owner.
      reserved = 65536;
      start = idmapBase - reserved;
      count = reserved + idmapSize;
      identityHostIds = lib.sort builtins.lessThan capabilityGids;
      uid = [
        (row 0 idmapBase idmapSize)
      ];
      gid = gidRows idmapBase idmapSize identityHostIds;
    in
    assert lib.assertMsg (
      idmapSize == reserved && start >= reserved
    ) "Incus needs a 65536-ID isolated slot above its reserved range and system IDs";
    {
      inherit uid gid identityHostIds;
      rawIdmap = lib.concatMapStringsSep "\n" (id: "gid ${toString id} ${toString id}") identityHostIds;
      permittedHostGidRanges = lib.concatMapStringsSep "," toString identityHostIds;
      subordinateUidRanges = [
        {
          startUid = start;
          inherit count;
        }
      ];
      subordinateGidRanges = [
        {
          startGid = start;
          inherit count;
        }
      ]
      ++ map (id: {
        startGid = id;
        count = 1;
      }) identityHostIds;
      hostUid = hostId uid;
      hostGid = hostId gid;
    };
}
