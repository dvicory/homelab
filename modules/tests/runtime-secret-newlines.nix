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
    in
    {
      checks.runtime-secret-newlines =
        pkgs.runCommand "runtime-secret-newlines"
          { nativeBuildInputs = [ pkgs.python3 pkgs.kubectl ]; }
          ''
            python3 - ${preparer} <<'PY'
            import base64
            import json
            from pathlib import Path
            import stat
            import subprocess
            import sys

            token = ("monitoring", "alertmanager-delivery", "pushover-token")
            user = ("monitoring", "alertmanager-delivery", "pushover-user-key")
            generic = ("synthetic", "credentials", "payload")
            cases = {
                "token-unchanged": (token, b"token", b"token"),
                "token-lf": (token, b"token\n", b"token"),
                "user-crlf": (user, b"user\r\n", b"user"),
                "token-mixed-endings": (token, b"token\n\r\n\n", b"token"),
                "token-spaces": (token, b" token \t\r\n", b" token \t"),
                "token-lone-cr": (token, b"token\r", b"token\r"),
                "token-embedded-newline-not-repaired": (token, b"first\nsecond\r\n", b"first\nsecond"),
                "opaque-intentional-lf": (generic, b"first\nsecond\n", b"first\nsecond\n"),
                "opaque-intentional-crlf": (generic, b"first\r\nsecond\r\n", b"first\r\nsecond\r\n"),
                "opaque-binary": (generic, b"\x00\xff\nvalue\r\n", b"\x00\xff\nvalue\r\n"),
                "opaque-newline-only": (generic, b"\r\n\n", b"\r\n\n"),
                "tls-final-newline": (
                    ("synthetic", "certificate", "tls.crt"),
                    b"-----BEGIN CERTIFICATE-----\nsynthetic\n-----END CERTIFICATE-----\n",
                    b"-----BEGIN CERTIFICATE-----\nsynthetic\n-----END CERTIFICATE-----\n",
                ),
                "same-key-other-namespace": (
                    ("other", "alertmanager-delivery", "pushover-token"), b"token\n", b"token\n"
                ),
                "same-key-other-secret": (
                    ("monitoring", "other", "pushover-token"), b"token\r\n", b"token\r\n"
                ),
                "sibling-key": (
                    ("monitoring", "alertmanager-delivery", "telegram-bot-token"), b"bot\n", b"bot\n"
                ),
            }
            source_dir = Path("source")
            staged_dir = Path("staged")
            source_dir.mkdir(mode=0o700)
            staged_dir.mkdir(mode=0o700)
            arguments = ["kubectl", "create", "secret", "generic", "synthetic",
                         "--dry-run=client", "-o", "json"]
            for name, (target, original, expected) in cases.items():
                source = source_dir / name
                staged = staged_dir / name
                source.write_bytes(original)
                source.chmod(0o400)
                subprocess.run([sys.argv[1], str(source), str(staged), *target], check=True)
                assert source.read_bytes() == original, f"{name}: source changed"
                assert stat.S_IMODE(source.stat().st_mode) == 0o400, f"{name}: source permissions changed"
                assert staged.read_bytes() == expected, f"{name}: staged content"
                assert stat.S_IMODE(staged.stat().st_mode) == 0o400, f"{name}: private copy permissions"
                arguments.append(f"--from-file={name}={staged}")
            published = json.loads(subprocess.check_output(arguments))
            assert {key: base64.b64decode(value) for key, value in published["data"].items()} == {
                name: expected for name, (_, _, expected) in cases.items()
            }
            for name, target, original in [
                ("empty-generic", generic, b""),
                ("empty-token", token, b""),
                ("token-only-endings", token, b"\r\n\n"),
            ]:
                source = source_dir / name
                staged = staged_dir / name
                source.write_bytes(original)
                source.chmod(0o400)
                result = subprocess.run([sys.argv[1], str(source), str(staged), *target])
                assert result.returncode != 0, f"{name}: empty value accepted"
                assert source.read_bytes() == original, f"{name}: source changed"
                assert stat.S_IMODE(source.stat().st_mode) == 0o400, f"{name}: source permissions changed"
                assert staged.read_bytes() == b"", f"{name}: unexpected staged content"
            print("Private-copy preparation and Secret encoding preserve generic bytes; only typed Pushover fields trim LF/CRLF, and empty values are refused.")
            PY
            touch "$out"
          '';
    };
}
