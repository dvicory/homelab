"""Household Jellyfin and Seerr sessions, explicit approval and native Arr handoff."""
import secrets
import time
from pathlib import Path

import media_catalog as catalog


def start_catalog(root, command, copy_text, run, mount, image):
    # Only the three clients trust this run's certificate, on the internal network.
    hosts = (catalog.TMDB, catalog.RADARR, catalog.SONARR, catalog.SONARR_SERVICES, catalog.XEM)
    cert, key = root / "catalog.crt", root / "catalog.key"
    command("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-keyout", str(key), "-out", str(cert), "-subj", "/CN=" + catalog.TMDB,
            "-addext", "subjectAltName=" + ",".join("DNS:" + host for host in hosts))
    copy_text(cert.name, cert.read_text())
    copy_text(key.name, key.read_text())
    copy_text("catalog.py", Path(catalog.__file__).read_text())
    trust = mount(cert.name, "/catalog.crt", True)
    run("catalog", image, *(arg for host in hosts for arg in ("--network-alias", host)),
        *trust, *mount(key.name, "/catalog.key", True), *mount("catalog.py", "/catalog.py", True),
        "--entrypoint", "/lsiopy/bin/python", argv=("/catalog.py",), detached=True)
    arr = [*trust, "-e", "SSL_CERT_FILE=/catalog.crt"]
    return {"radarr": arr, "sonarr": arr, "seerr": [*trust, "-e", "NODE_EXTRA_CA_CERTS=/catalog.crt"]}


def request_media(ports, request, api, jellyfin_admin_token, seerr_api, seerr_write, policy, require, denied):
    username, password = "household", secrets.token_hex(24)
    user = request(ports["jellyfin"], "/Users/New", jellyfin=True, key=jellyfin_admin_token,
                   method="POST", body={"Name": username, "Password": password})
    auth = request(ports["jellyfin"], "/Users/AuthenticateByName", jellyfin=True, device="household",
                   method="POST", body={"Username": username, "Pw": password})
    token = auth["AccessToken"]
    me = request(ports["jellyfin"], "/Users/Me", jellyfin=True, device="household", key=token)
    require(me["Id"] == user["Id"] and me["Policy"]["IsAdministrator"] is False,
            "Jellyfin household session does not belong to the ordinary user")
    denied(lambda: request(ports["jellyfin"], "/Auth/Keys", jellyfin=True, device="household", key=token))

    # Seerr's API key acts as the owner. Keep it entirely out of household calls.
    session = {}

    def household(path, method="GET", body=None):
        return request(ports["seerr"], "/api/v1" + path, session=session, method=method, body=body)

    login = household("/auth/jellyfin", "POST", {"username": username, "password": password,
                                                "email": "household@fixture.invalid"})
    member = household("/auth/me")
    require(member["id"] == login["id"] != 1 and member["jellyfinUserId"] == user["Id"]
            and member["jellyfinUsername"] == username, "Seerr session lost Jellyfin household identity")
    denied(lambda: household("/settings/main"), (403,))

    records = {}
    for app, endpoint, title, payload in (
        ("radarr", "/movie", catalog.MOVIE, {"mediaType": "movie", "mediaId": catalog.MOVIE_ID}),
        ("sonarr", "/series", catalog.SERIES, {"mediaType": "tv", "mediaId": catalog.SERIES_ID, "seasons": [1]}),
    ):
        pending = household("/request", "POST", {**payload, "is4k": False})
        path = f"/request/{pending['id']}"
        require(pending["status"] == 1 and pending["requestedBy"]["id"] == member["id"]
                and pending["media"]["tmdbId"] == payload["mediaId"], app + " request not pending for household")
        if app == "sonarr":
            require(pending["is4k"] is False, "Seerr queued an ordinary TV request as 4K")
            require([s["seasonNumber"] for s in pending["seasons"]] == [1], "Seerr changed requested season")
            matches = api(app, f"/series/lookup?term=tvdb:{catalog.TVDB_ID}")
            require(len(matches) == 1 and matches[0]["title"] == title,
                    "Sonarr could not resolve the requested TVDB series in the isolated catalog")
        denied(lambda: household(path + "/approve", "POST"), (403,))
        seerr_write(path + "/approve", "POST", None)

        # The request subscriber fills in the external ID asynchronously after Arr accepts the add.
        deadline = time.monotonic() + 90
        while True:
            approved = household(path)
            require(approved["status"] == 2, f"{app} request delivery status {int(approved['status'])}")
            require(approved["modifiedBy"]["id"] == 1 and approved["requestedBy"]["id"] == member["id"],
                    app + " lost approving owner or original requester")
            native_id = approved["media"].get("externalServiceId")
            if native_id:
                break
            require(time.monotonic() < deadline, "Seerr did not link request to " + app)
            time.sleep(1)

        if app == "sonarr":
            require(approved["is4k"] is False and approved["media"].get("serviceId4k") is None
                    and approved["media"].get("externalServiceId4k") is None,
                    "Seerr linked the ordinary TV request to 4K Sonarr")
        server, = [s for s in seerr_api("/settings/" + app) if s["isDefault"] and not s["is4k"]]
        record = api(app, f"{endpoint}/{native_id}")
        require(approved["media"]["serviceId"] == server["id"] and record["title"] == title
                and record["tmdbId"] == payload["mediaId"] and record["monitored"] is True
                and record["qualityProfileId"] == server["activeProfileId"]
                and record["path"].startswith(policy["arr"][app]["standard"]["root"].rstrip("/") + "/"),
                app + " request landed on the wrong server, title, profile or root")
        records[app] = record

    series = records["sonarr"]
    require(series["tvdbId"] == catalog.TVDB_ID and
            [s["seasonNumber"] for s in series["seasons"] if s["monitored"]] == [1],
            "Sonarr did not monitor the requested season")
    while not any(e["seasonNumber"] == e["episodeNumber"] == 1 and e["monitored"]
                  for e in api("sonarr", f"/episode?seriesId={series['id']}")):
        require(time.monotonic() < deadline, "Sonarr did not populate the requested episode")
        time.sleep(1)
    return token, records
