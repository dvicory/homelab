"""Only the external metadata read by Seerr's TheMovieDb and Arr's SkyHookProxy."""
import json
import ssl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TMDB = "api.themoviedb.org"
RADARR = "api.radarr.video"
SONARR = "skyhook.sonarr.tv"
SONARR_SERVICES = "services.sonarr.tv"
XEM = "thexem.info"
MOVIE = "Fixture Harbor"
SERIES = "Fixture Valley"
MOVIE_ID, SERIES_ID, TVDB_ID = 990001, 990002, 990003
DATE = "2024-01-01"

CATALOG = {
    # Sonarr consults these on series add. Waiting for external DNS on the
    # isolated network can exceed Seerr's 10s timeout after the add commits.
    (SONARR_SERVICES, "/v1/dailyseries"): [],
    (SONARR_SERVICES, "/v1/scenemapping"): [],
    (XEM, "/map/allNames"): {"result": "success", "data": {}},
    (XEM, "/map/havemap"): {"result": "success", "data": []},
    (TMDB, f"/3/movie/{MOVIE_ID}"): {
        "id": MOVIE_ID, "title": MOVIE, "release_date": DATE, "original_language": "en",
        "external_ids": {"imdb_id": "tt0990001"}, "genres": [], "keywords": {"keywords": []},
    },
    (TMDB, f"/3/tv/{SERIES_ID}"): {
        "id": SERIES_ID, "name": SERIES, "first_air_date": DATE, "original_language": "en",
        "external_ids": {"imdb_id": "tt0990002", "tvdb_id": TVDB_ID},
        "genres": [], "keywords": {"results": []}, "seasons": [{"season_number": 1, "episode_count": 1}],
    },
    (RADARR, f"/v1/movie/{MOVIE_ID}"): {
        "tmdbId": MOVIE_ID, "imdbId": "tt0990001", "title": MOVIE, "originalTitle": MOVIE,
        "originalLanguage": "en", "year": 2024, "digitalRelease": DATE + "T00:00:00Z",
        "credits": {"cast": [], "crew": []}, "alternativeTitles": [], "translations": [],
        "certifications": [], "images": [], "movieRatings": {"tmdb": {"type": "User", "count": 1, "value": 7}},
    },
    (SONARR, f"/v1/tvdb/shows/en/{TVDB_ID}"): {
        "tvdbId": TVDB_ID, "tmdbId": SERIES_ID, "imdbId": "tt0990002", "title": SERIES,
        "slug": "fixture-valley", "originalLanguage": "en", "firstAired": DATE, "status": "ended",
        "network": "Fixture", "overview": "A synthetic series.", "runtime": 45,
        "images": [], "actors": [], "genres": [], "lastAired": DATE,
        "malIds": [], "aniListIds": [], "seasons": [{"seasonNumber": 1, "images": []}],
        "episodes": [{"tvdbId": 990004, "seasonNumber": 1, "episodeNumber": 1, "title": "Pilot",
                      "overview": "A synthetic episode.",
                      "airDate": DATE, "airDateUtc": DATE + "T00:00:00Z", "runtime": 45}],
    },
}


class Catalog(BaseHTTPRequestHandler):
    def log_message(self, *args):
        # Never log provider query strings, even for a failed lookup.
        pass

    def do_GET(self):
        item = CATALOG.get((self.headers["Host"], self.path.partition("?")[0].rstrip("/")))
        if item is None:
            self.send_error(404)
            return
        body = json.dumps(item).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/catalog.crt", "/catalog.key")
    with ThreadingHTTPServer(("", 443), Catalog) as server:
        server.socket = context.wrap_socket(server.socket, server_side=True)
        server.serve_forever()
