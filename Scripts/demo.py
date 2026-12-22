#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Offline Seikai demo for macOS. Run with python3 Scripts/demo.py (Swift and FFmpeg on PATH).

One fictional viewer, no account needed. Wait ten seconds, then choose Continue in
the app. Sign Out clears the app's grant. Restart this process to reset the library.
"""

import hashlib
import json
import re
import subprocess
import time
from collections import OrderedDict
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from socketserver import ThreadingTCPServer
from threading import Lock
from urllib.parse import parse_qs, unquote, urlsplit
from uuid import uuid4

SCRIPTS = Path(__file__).resolve().parent
CACHE = SCRIPTS.parent / ".build" / "demo"
ORIGIN = "http://localhost:43983"
TOKEN = "offline-demo"
SECONDS = 180
SIZES = {"720p": "1280:720", "480p": "852:480"}

# In popularity order. The seasons move with the calendar so Discover works year-round.
SERIES = [
    ("Cloudline Express", "Adventure,Fantasy", 92, "An apprentice conductor takes the night train above the clouds. Her first passenger has a ticket for a station that vanished a century ago."),
    ("Lantern Relay", "Action,Fantasy", 88, "Each winter the keepers race to carry a spark across the mountain passes. This year a lost courier brings back a second flame, and every lantern in the valley turns blue."),
    ("Signal Orchard", "Mystery,Sci-Fi", 86, "An orchard grows on a rooftop. Its fruit picks up radio signals from a city under the sea."),
    ("Copper Finch", "Action,Mecha", 81, "Two mechanics build a tiny brass bird to guide their village through a dust storm."),
    ("Frost Almanac", "Drama,Romance", 78, "A winter diary finds its way back to the weather station where two friends last met."),
    ("Kite Circuit", "Action,Sports", 85, "A retired pilot and a rookie navigator enter the cliffside kite races with a sail stitched from maps."),
    ("Fern Observatory", "Mystery,Adventure", 80, "In a forest of giant ferns, a telescope points at the roots instead of the stars."),
    ("Violet Sound", "Drama,Music", 89, "A quartet sails north to record the voice of a glacier before the spring thaw."),
    ("Paper Moons", "Fantasy,Comedy", 90, "The moon makers go on holiday and leave a pair of origami artists in charge."),
    ("Saltwind Arcade", "Comedy,Slice of Life", 76, "Three neighbors reopen the boardwalk arcade, one stubborn machine at a time."),
    ("A Map of Rain", "Adventure,Romance", 94, "Two cartographers follow a river that exists only in the rain."),
    ("Last Tram to Ember", "Mystery,Thriller", 83, "Every night an empty tram rolls into the depot with one more seat missing."),
    ("Pocket Thunder", "Action,Comedy", 79, "A storm small enough to fit in a pocket keeps escaping at the worst times."),
    ("Cloudline Letters", "Adventure,Fantasy", 82, "Letters from the sky railway reach the town below for the very first time."),
    ("The Glass Tide", "Drama,Sci-Fi", 87, "When the ocean turns to glass, a lighthouse keeper sets out on foot."),
    ("Juniper Weekend", "Romance,Slice of Life", 77, "The summer ferry brings two rival bakers to the smallest market on the coast."),
    ("Harbor of Bells", "Music,Drama", 91, "A bell tuner returns home to teach the fishing fleet a new song."),
    ("Neon Heron", "Action,Sci-Fi", 84, "An electric heron leads a detective through an abandoned district."),
    ("Stone Carousel", "Fantasy,Mystery", 0, "A sculptor discovers a hidden workshop under the fairground."),
    ("Peach Comet", "Comedy,Sci-Fi", 0, "A traveling fruit stand makes a wrong turn on the way to orbit."),
    ("North of Noon", "Adventure,Drama", 0, "An explorer searches for the edge of endless daylight."),
    ("Firefly Atlas", "Fantasy,Romance", 0, "Two hikers draw their own constellations in the meadow."),
    ("Tidal League", "Action,Sports", 0, "A coastal town hosts its first underwater tournament."),
    ("Hollow Echo", "Mystery,Supernatural", 0, "An echo in the canyon starts answering questions."),
]


def catalog():
    today = time.localtime()
    shows = {}
    for i, (title, genres, score, description) in enumerate(SERIES, 1):
        quarter = 0 if i <= 10 else -1 if i <= 18 else 1
        offset, season = divmod((today.tm_mon - 1) // 3 + quarter, 4)
        shows[str(i)] = dict(
            id=str(i), title=title, genres=genres.split(","), score=score, description=description,
            year=today.tm_year + offset, season=("WINTER", "SPRING", "SUMMER", "FALL")[season],
            status={0: "RELEASING", -1: "FINISHED", 1: "NOT_YET_RELEASED"}[quarter],
            format="MOVIE" if 14 <= i <= 18 else "TV", cover=f"/v1/covers/{i}", banner=f"/v1/banners/{i}",
        )
    return shows


SHOWS = catalog()
RELATED = {
    "1": [("PREQUEL", "12"), ("SPIN_OFF", "14")],
    "12": [("SEQUEL", "1")],
    "14": [("PARENT", "1")],
}
EPISODES = {}
PLAYABLE = set()
ART = {}
for key, show in SHOWS.items():
    ART[show["cover"]] = CACHE / f"cover{key}.jpg"
    ART[show["banner"]] = CACHE / f"sky{key}.jpg"
    count = {"RELEASING": 8, "FINISHED": 12, "NOT_YET_RELEASED": 0}[show["status"]]
    if show["format"] == "MOVIE":
        count = 1
    EPISODES[key] = []
    for n in range(1, count + 1):
        episode = f"{key}:{n}"
        PLAYABLE.add(episode)
        EPISODES[key].append(dict(id=episode, number=n, title=f"Episode {n}"))
        image = (int(key) + n - 2) % len(SHOWS) + 1
        ART[f"/v1/thumbnails/{episode}"] = ART[f"/v1/thumbnails/{episode}/saved"] = CACHE / f"sky{image}.jpg"


def browse(query):
    params = {name: values[0] for name, values in query.items()}
    page = max(1, int(params.get("page", 1)))
    genres = set(query.get("genre", []))
    minimum = int(params.get("minScore", 0))
    text = params.get("q", "").strip().casefold()
    filters = [k for k in ("season", "year", "status", "format") if k in params]
    items = [s for s in SHOWS.values() if s["score"] >= minimum and text in s["title"].casefold()
             and genres.issubset(s["genres"]) and all(str(s[k]) == params[k] for k in filters)]
    if params.get("sort") == "score":
        items.sort(key=lambda s: -s["score"])
    elif params.get("sort") == "trending":
        chart = ["3", "9", "4", "6", "12", "18", "22", "20"]
        items.sort(key=lambda s: chart.index(s["id"]) if s["id"] in chart else len(chart))
    end = page * 12
    return dict(items=items[end - 12:end], page=page, hasNext=end < len(items), stale=False)


def schedule(query):
    dates = query.get("date", [])
    if len(query) != 1 or len(dates) != 1:
        return 400
    try:
        day = datetime.strptime(dates[0], "%Y-%m-%d").replace(tzinfo=timezone.utc)
    except ValueError:
        return 400
    offset = (day.date() - datetime.now(timezone.utc).date()).days
    if day.date().isoformat() != dates[0] or not -7 <= offset <= 8:
        return 400
    # One episode per day, with today's episode at the end of each demo queue.
    airing = [show for show in SHOWS.values() if show["status"] == "RELEASING"]
    items = [dict(show=show, episode=len(EPISODES[show["id"]]) + offset,
                  airingAt=int(day.timestamp()) + (2 * i + 1) * 3600) for i, show in enumerate(airing)]
    return dict(items=items, stale=False, asOf=expires(0))


def prepare_media():
    CACHE.mkdir(parents=True, exist_ok=True)
    if not all(path.is_file() for path in ART.values()):
        subprocess.run(["swift", SCRIPTS / "demo_art.swift", str(len(SHOWS))], cwd=CACHE, check=True)

    # A slow pan across eighteen postcards, with a choice of chimes or wind. No burned-in text.
    captions = []
    for i in range(SECONDS // 10):
        stamp = f"00:{i // 6:02}:{i % 6}"
        captions.append(f"{i + 1}\n{stamp}1,000 --> {stamp}6,000\n{SERIES[i][0]}\n\n")
    for source, size in SIZES.items():
        target = CACHE / f"{source}.mp4"
        if not target.exists():
            subprocess.run([
                "ffmpeg", "-v", "error", "-y", "-framerate", "1/10", "-start_number", "1", "-i", "sky%d.jpg",
                "-f", "lavfi", "-i", "aevalsrc=0.05*(sin(440*PI*t)+sin(660*PI*t))*sin(PI*t/4)^6:s=48000",
                "-f", "lavfi", "-i", "anoisesrc=c=pink:a=0.15:r=48000:s=42,lowpass=f=800",
                "-f", "srt", "-i", "pipe:0", "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s",
                "-t", str(SECONDS), "-vf", f"fps=24,crop=1280:720:'40+24*mod(t,10)':90,scale={size},setsar=1",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-g", "96", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "48k", "-metadata:s:a:0", "handler_name=Chimes",
                "-metadata:s:a:1", "handler_name=Wind", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng",
                "-movflags", "+faststart", "render.mp4",
            ], cwd=CACHE, input="".join(captions).encode(), check=True)
            (CACHE / "render.mp4").replace(target)
        content = target.read_bytes()
        MEDIA[f"/v1/media/{source}.mp4"] = memoryview(content), f'"{hashlib.sha256(content).hexdigest()}"'


MEDIA = {}
LOCK = Lock()
pairings = {}
playing = {}
library = OrderedDict((str(i), "watching") for i in range(1, 9))
library.update({"9": "planned", "10": "planned", "19": "planned", "11": "completed", "12": "dropped"})
recent = {}
hidden = set()


def save(episode, position, duration, ended=False):
    hidden.discard(episode)
    previous = recent.pop(episode, {})
    recent[episode] = dict(show=SHOWS[episode.split(":")[0]], episodeId=episode,
                           positionMs=position, durationMs=duration, resumable=0 < position * 10 < duration * 9,
                           completed=ended or position * 100 >= duration * 85 or previous.get("completed", False))


# Saves are returned newest first; list order changes only on explicit edits.
for episode, seconds in [("2:2", SECONDS), ("5:4", 60), ("4:5", 29), ("3:2", 110), ("2:3", 73), ("1:1", 42)]:
    save(episode, seconds * 1000, SECONDS * 1000)


def home(query):
    visible = [row for ep, row in reversed(recent.items()) if ep not in hidden]
    if query.get("recent") == ["continue-watching"]:
        newest = {}
        for row in visible:
            newest.setdefault(row["show"]["id"], row)
        visible = [row for row in newest.values() if row["resumable"]]
    show = query.get("show", [None])[0]
    latest = next(({k: row[k] for k in ("episodeId", "positionMs", "durationMs")}
                   for row in reversed(recent.values()) if row["show"]["id"] == show and row["positionMs"]), None)
    return dict(library=[dict(show=SHOWS[k], status=v) for k, v in library.items()], recent=visible[:36], latest=latest)


def viewer(show):
    episodes = [ep["id"] for ep in EPISODES[show]]
    progress = {ep: {k: row[k] for k in ("positionMs", "durationMs", "completed", "resumable")}
                for ep, row in reversed(recent.items()) if ep in episodes}
    status = library.get(show, "")
    state = dict(showId=show, listStatus=status, episodeCount=len(episodes), progress=progress)
    if not episodes:
        return state
    latest = next((ep for ep, row in progress.items() if row["positionMs"]), None)
    if latest and progress[latest]["resumable"]:
        state.update(episodeId=latest, action="resume")
    elif latest and latest != episodes[-1]:
        state.update(episodeId=episodes[episodes.index(latest) + 1], action="next")
    else:
        replay = latest or (SHOWS[show]["format"] == "MOVIE" and status == "completed")
        state.update(episodeId=episodes[0], action="replay" if replay else "play")
    return state


def expires(seconds):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + seconds))


def valid_show_id(key):
    return re.fullmatch(r"[1-9][0-9]{0,9}", key) and int(key) <= 2147483647


def api(method, path, query, body):
    if method == "POST" and path == "/v1/pairings":
        key = uuid4().hex
        pairings[key] = time.monotonic()
        return dict(id=key, code=key[:6].upper(), secret="demo", demo=True, verificationUrl=ORIGIN + "/#pair",
                    interval=5, expiresAt=expires(300))
    match = re.fullmatch(r"/v1/pairings/(\w+)/(poll|exchange)", path)
    if method == "POST" and match:
        key, action = match.groups()
        age = time.monotonic() - pairings[key]
        if age >= 300 or body["secret"] != "demo":
            return 400
        if action == "poll":
            return dict(account="Replay Viewer" if age >= 10 else None)
        if age < 10:
            return 409
        del pairings[key]
        return dict(deviceId=key, token=TOKEN, expiresAt=expires(86400 * 30))

    if method == "GET" and path == "/v1/home":
        return home(query)
    if method == "GET" and path == "/v1/browse":
        return browse(query)
    if method == "GET" and path == "/v1/schedule":
        return schedule(query)
    route, _, key = path.rpartition("/")
    if method == "GET" and route == "/v1/shows":
        related = [dict(relation=kind, show=SHOWS[other]) for kind, other in RELATED.get(key, [])]
        return dict(show=SHOWS[key], episodes=EPISODES[key], related=related, stale=False)
    if method == "GET" and key == "viewer" and route.startswith("/v1/shows/"):
        show = route.removeprefix("/v1/shows/")
        if not valid_show_id(show):
            return 400
        return viewer(show) if show in SHOWS else 202
    if method in {"DELETE", "PUT"} and route == "/v1/me/continue-watching":
        if not valid_show_id(key):
            return 400
        episodes = [ep for ep in recent if ep.startswith(key + ":")]
        if method == "DELETE":
            hidden.update(episodes)
        else:
            hidden.difference_update(episodes)
        return 204
    if method == "GET" and key == "episode-titles" and route.startswith("/v1/shows/"):
        show = route.removeprefix("/v1/shows/")
        if show not in SHOWS:
            return 404
        return dict(titles={"1:5": "The Lost Ticket", "1:6": "A Station Above the Clouds"} if show == "1" else {})
    if route == "/v1/me/list" and key in SHOWS:
        if method == "DELETE":
            library.pop(key, None)
            return 204
        if method == "PUT":
            if body["status"] not in ("watching", "planned", "completed", "dropped"):
                return 400
            library[key] = body["status"]
            library.move_to_end(key, last=False)
            return 204

    if method in {"GET", "POST"} and key == "sources" and route.startswith("/v1/episodes/"):
        if method == "POST" and (not isinstance(body, dict) or set(body) != {"play"} or body["play"] is not True):
            return 400
        episode = route.removeprefix("/v1/episodes/")
        if episode in PLAYABLE:
            return dict(items=[dict(id=s, kind="local", title=f"Skyways · {s}") for s in SIZES], playbackConfigured=True)
    if method == "POST" and path == "/v1/playbacks":
        episode, source = body["episodeId"], body["sourceId"]
        if episode not in PLAYABLE or source not in SIZES:
            return 404
        playback = uuid4().hex
        playing[episode] = (playback, 0)
        bookmark = recent.get(episode)
        resume = bookmark and bookmark["resumable"]
        return dict(id=playback, sourceId=source, url=f"/v1/media/{source}.mp4",
                    positionMs=bookmark["positionMs"] if resume else 0)
    if method == "GET" and key == "skips" and route.startswith("/v1/playbacks/"):
        playback = route.removeprefix("/v1/playbacks/")
        episode = next((ep for ep, (active, _) in playing.items() if active == playback), None)
        if not episode:
            return 404
        values = query.get("durationMs", [])
        if len(values) != 1 or not re.fullmatch(r"[1-9][0-9]*", values[0]):
            return 400
        if episode not in ("1:3", "1:4") or abs(int(values[0]) - SECONDS * 1000) > 1000:
            return dict(items=[])
        prefix = "mixed-" if episode == "1:4" else ""
        return dict(items=[
            dict(kind=prefix + "opening", startMs=5000, endMs=20000),
            dict(kind="recap", startMs=25000, endMs=40000),
            dict(kind=prefix + "ending", startMs=145000, endMs=165000),
        ])
    if method == "PUT" and route == "/v1/progress":
        playback, last = playing.get(key, (None, 0))
        if not playback or playback != body["playbackId"] or body["seq"] <= last:
            return 409
        position, duration = body["positionMs"], body["durationMs"]
        if not all(type(v) is int for v in (position, duration, body["seq"])) or not isinstance(body["ended"], bool):
            return 400
        if not 0 <= position <= duration or not 0 < duration <= 86400000:
            return 400
        save(key, position, duration, body["ended"])
        playing[key] = (playback, body["seq"])
        return 204
    if method == "DELETE" and route == "/v1/playbacks":
        for episode, (playback, _) in playing.items():
            if playback == key:
                del playing[episode]
                break
        return 204
    return 404


class DemoServer(ThreadingTCPServer):
    # HTTPServer performs a reverse DNS lookup on startup, even for loopback.
    allow_reuse_address = True
    daemon_threads = True


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # No request paths, headers or searches in logs.

    def reply(self, status, data=b"", mime="application/json", headers=None):
        self.send_response(status)
        if status != 204:
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def video(self, data, tag):
        headers = {"ETag": tag, "Accept-Ranges": "bytes"}
        size = len(data)
        request = self.headers.get("Range")
        if self.command == "HEAD" or not request or self.headers.get("If-Range", tag) != tag:
            return self.reply(200, data, "video/mp4", headers)
        match = re.fullmatch(r"bytes=([0-9]{0,18})-([0-9]{0,18})", request)
        first, last = match.groups() if match else ("", "")
        start = int(first) if first else max(0, size - int(last or 0))
        end = min(size - 1, int(last)) if first and last else size - 1
        if start > end:
            headers["Content-Range"] = f"bytes */{size}"
            return self.reply(416, headers=headers)
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
        self.reply(206, data[start:end + 1], "video/mp4", headers)

    def handle_request(self):
        try:
            url = urlsplit(self.path)
            path = unquote(url.path)
            if path.endswith("/viewer") or path.startswith("/v1/me/continue-watching/"):
                if self.headers.get("Authorization") != f"Bearer {TOKEN}":
                    return self.reply(401)
            if self.command in ("GET", "HEAD"):
                if path == "/":
                    return self.reply(200, b"Offline demo. Wait ten seconds, then choose Continue in the app.", "text/plain")
                if path in ART:
                    return self.reply(200, ART[path].read_bytes(), "image/jpeg")
                if path in MEDIA:
                    return self.video(*MEDIA[path])
            length = int(self.headers.get("Content-Length", 0))
            if not 0 <= length <= 16384:
                return self.reply(400)
            body = json.loads(self.rfile.read(length)) if length else {}
            with LOCK:
                result = api(self.command, path, parse_qs(url.query, keep_blank_values=path == "/v1/schedule"), body)
            if isinstance(result, int):
                return self.reply(result)
            self.reply(200, json.dumps(result).encode())
        except KeyError:
            self.reply(404)
        except (ValueError, TypeError):
            self.reply(400)
        except ConnectionError:
            pass  # Seeks and scrolling cancel reads.

    do_HEAD = do_GET = do_POST = do_PUT = do_DELETE = handle_request


if __name__ == "__main__":
    print("Preparing offline artwork and media…", flush=True)
    prepare_media()
    with DemoServer(("127.0.0.1", 43983), Handler) as server:
        print(f"Demo ready at {ORIGIN}. Press Ctrl-C to stop.", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
