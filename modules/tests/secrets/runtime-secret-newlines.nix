{
  config,
  den,
  lib,
  ...
}:
{
  perSystem =
    { pkgs, ... }:
    let
      secrets = den.aspects.services.kubernetes-runtime-secrets.nixos {
        host = config.den.hosts.x86_64-linux.hvn-hyp1;
        inherit lib pkgs;
      };
      preparer = secrets.system.build.prepare-runtime-secret;
      argo =
        key:
        let
          entry = config.flake.clusterResources.prod-home.runtimeSecrets."argocd--argocd-secret--${key}";
        in
        builtins.toJSON [
          entry.format
          (entry.validator pkgs)
        ];
    in
    {
      checks.runtime-secret-newlines =
        pkgs.runCommand "runtime-secret-newlines" { nativeBuildInputs = [ pkgs.python3 ]; }
          ''
            python3 - ${preparer} <<'PY'
            from pathlib import Path
            import stat
            import subprocess
            import sys

            line = ["single-line"]
            raw = ["verbatim"]
            password = ${argo "admin.password"}
            mtime = ${argo "admin.passwordMtime"}
            server_key = ${argo "server.secretkey"}
            bcrypt = b"$2b$10$" + b"a" * 53
            timestamp = b"2026-02-28T08:30:00Z"
            cases = {
                "empty-raw": (raw, b"", None),
                "empty-line": (line, b"", None),
                "only-ending": (line, b"\r\n", None),
                "unchanged": (line, b"token", b"token"),
                "lf": (line, b"token\n", b"token"),
                "crlf": (line, b"token\r\n", b"token"),
                "spaces": (line, b" token \t\r\n", b" token \t"),
                "numeric": (line, b"001234\n", b"001234"),
                "lone-cr": (line, b"token\r", None),
                "internal-cr": (line, b"first\rsecond", None),
                "extra-ending": (line, b"token\n\n", None),
                "multiple-lines": (line, b"first\nsecond\r\n", None),
                "embedded-nul": (line, b"tok\n\x00x\n", None),
                "nul-on-line": (line, b"tok\x00x\n", None),
                "same-key-raw": (raw, b"token\r\n", b"token\r\n"),
                "argo-hash": (password, bcrypt, bcrypt),
                "argo-hash-lf": (password, bcrypt + b"\n", bcrypt),
                "argo-hash-crlf": (password, bcrypt + b"\r\n", bcrypt),
                "argo-time": (mtime, timestamp, timestamp),
                "argo-time-lf": (mtime, timestamp + b"\n", timestamp),
                "argo-time-crlf": (mtime, timestamp + b"\r\n", timestamp),
                "argo-blank": (password, b"\n", None),
                "argo-plaintext": (password, b"not-a-hash\n", None),
                "argo-two-lines": (password, bcrypt + b"\n" + bcrypt, None),
                "argo-extra-line": (mtime, timestamp + b"\n\n", None),
                "argo-space": (password, bcrypt + b" \n", None),
                "argo-nul": (password, bcrypt + b"\x00\n", None),
                "argo-invalid-date": (mtime, b"2026-02-30T08:30:00Z\n", None),
                "argo-non-rfc3339": (mtime, b"2026-02-28", None),
                "argo-generated": (server_key, b"x" * 32, b"x" * 32),
                "argo-short-key": (server_key, b"x" * 31, None),
                "argo-key-invalid-byte": (server_key, b"x" * 32 + b"\x00", None),
                "argo-generated-lf": (server_key, b"x" * 32 + b"\n", None),
                "opaque-binary": (raw, b"\x00\xff\nvalue\r\n", b"\x00\xff\nvalue\r\n"),
                "opaque-newline-only": (raw, b"\r\n\n", b"\r\n\n"),
            }
            for name, (options, original, expected) in cases.items():
                source = Path(name)
                staged = Path(name + ".staged")
                source.write_bytes(original)
                source.chmod(0o400)
                result = subprocess.run([sys.argv[1], str(source), str(staged), *options])
                assert source.read_bytes() == original, f"{name}: source changed"
                assert stat.S_IMODE(source.stat().st_mode) == 0o400, f"{name}: source permissions changed"
                if expected is None:
                    assert result.returncode != 0, f"{name}: invalid value accepted"
                    continue
                result.check_returncode()
                assert staged.read_bytes() == expected, f"{name}: staged content"
                assert stat.S_IMODE(staged.stat().st_mode) == 0o400, f"{name}: private copy permissions"
            PY
            touch "$out"
          '';
    };
}
