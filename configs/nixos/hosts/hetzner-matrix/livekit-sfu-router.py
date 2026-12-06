"""Route MatrixRTC token requests to independent regional LiveKit SFUs."""

import asyncio
import base64
import hashlib
import json
import logging
import os
import time
from contextlib import nullcontext, suppress
from dataclasses import dataclass, field
from ipaddress import ip_address
from math import cos, radians, sin
from pathlib import Path
from weakref import WeakValueDictionary

import aiohttp
import jwt
import maxminddb
from aiohttp import web
from multidict import CIMultiDict
from yarl import URL

LOG = logging.getLogger("livekit-sfu-router")
LIST_ROOMS_PATH = "/twirp/livekit.RoomService/ListRooms"
MAX_BODY_BYTES = 64 * 1024
ERROR_CORS_HEADERS = {"Access-Control-Allow-Origin": "*", "Vary": "Origin"}
REQUEST_HEADERS = ("Content-Type", "Authorization", "Origin", "Accept", "User-Agent")
PREFLIGHT_HEADERS = ("Access-Control-Request-Method", "Access-Control-Request-Headers")
HOP_BY_HOP = frozenset({
    "connection", "content-length", "keep-alive", "proxy-authenticate",
    "proxy-authorization", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade",
})


@dataclass(frozen=True)
class Region:
    name: str
    jwt_url: str
    livekit_http_url: str
    key_file: str
    lat: float
    lon: float
    max_participants: int
    default: bool
    media_tcp_host: str | None = None
    media_tcp_port: int | None = None


@dataclass(frozen=True)
class Config:
    regions: tuple[Region, ...]
    listen_host: str = "127.0.0.1"
    listen_port: int = 8090
    status_listen_host: str = "127.0.0.1"
    status_listen_port: int = 8093
    geoip_db_path: str = ""
    probe_interval: float = 5.0
    probe_timeout: float = 3.0
    upstream_timeout: float = 10.0
    room_cache_ttl: float = 30.0
    fail_threshold: int = 2

    @classmethod
    def from_environment(cls):
        get = os.environ.get
        return cls(
            regions=tuple(Region(**entry) for entry in json.loads(os.environ["REGIONS_JSON"])),
            listen_host=get("LISTEN_HOST", "127.0.0.1"),
            listen_port=int(get("LISTEN_PORT", "8090")),
            status_listen_host=get("STATUS_LISTEN_HOST", "127.0.0.1"),
            status_listen_port=int(get("STATUS_LISTEN_PORT", "8093")),
            geoip_db_path=get("GEOIP_DB_PATH", ""),
            probe_interval=float(get("PROBE_INTERVAL_SECONDS", "5.0")),
            probe_timeout=float(get("PROBE_TIMEOUT_SECONDS", "3.0")),
            upstream_timeout=float(get("UPSTREAM_TIMEOUT_SECONDS", "10.0")),
            room_cache_ttl=float(get("ROOM_CACHE_TTL_SECONDS", "30.0")),
            fail_threshold=int(get("FAIL_THRESHOLD", "2")),
        )


@dataclass
class RegionState:
    config: Region
    livekit_ok: bool = False
    jwt_ok: bool = False
    media_ok: bool = False
    active_rooms: dict[str, int] = field(default_factory=dict)
    participants: int = 0
    consecutive_failures: int = 0
    media_consecutive_failures: int = 0
    last_probe_ok_ts: float | None = None
    last_error: str | None = None

    @property
    def can_serve_rooms(self):
        return self.livekit_ok and self.jwt_ok

    @property
    def ready(self):
        return self.can_serve_rooms and self.media_ok

    def health(self):
        return {
            "livekit_ok": self.livekit_ok, "jwt_ok": self.jwt_ok,
            "media_ok": self.media_ok, "ready": self.ready,
        }


class ProbeError(Exception):
    pass


async def read_body(request):
    size = request.content_length or 0
    if size > MAX_BODY_BYTES:
        raise web.HTTPRequestEntityTooLarge(
            max_size=MAX_BODY_BYTES, actual_size=size, headers=ERROR_CORS_HEADERS,
        )
    body = bytearray()
    async for chunk in request.content.iter_chunked(MAX_BODY_BYTES):
        body.extend(chunk)
        if len(body) > MAX_BODY_BYTES:
            raise web.HTTPRequestEntityTooLarge(
                max_size=MAX_BODY_BYTES, actual_size=len(body), headers=ERROR_CORS_HEADERS,
            )
    return bytes(body)


def list_rooms_token(key_file):
    with Path(key_file).open(encoding="utf-8") as keys:
        for raw in keys:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            key, _, secret = (part.strip() for part in line.partition(":"))
            if key and secret:
                now = int(time.time())
                return jwt.encode(
                    {"iss": key, "nbf": now - 5, "exp": now + 30, "video": {"roomList": True}},
                    secret, algorithm="HS256",
                )
            break
    raise ProbeError("Invalid LiveKit key file")


def room_alias(path, raw_body):
    try:
        body = json.loads(raw_body)
        if not isinstance(body, dict):
            return None
        if path == "/sfu/get":
            room_id, slot_id = body.get("room"), "m.call#ROOM"
        else:
            room_id, slot_id = body.get("room_id"), body.get("slot_id")
        if isinstance(room_id, str) and room_id and isinstance(slot_id, str) and slot_id:
            # MSC4195 hash derivation, as used by lk-jwt-service v0.9.0.
            payload = json.dumps([room_id, slot_id], ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            digest = hashlib.sha256(payload).digest()
            return base64.b64encode(digest).decode("ascii").rstrip("=")
    except (ValueError, RecursionError):
        pass
    return None


def haversine(lat, lon, region):
    # Ranking only: the haversine term is monotonic in great-circle distance.
    return sin(radians(region.lat - lat) / 2) ** 2 + (
        cos(radians(lat)) * cos(radians(region.lat)) * sin(radians(region.lon - lon) / 2) ** 2
    )


class Router:
    def __init__(self, config):
        self.config = config
        self.regions = {r.name: RegionState(r, media_ok=not r.media_tcp_host) for r in config.regions}
        defaults = [r for r in self.regions.values() if r.config.default]
        if len(defaults) != 1 or len(self.regions) != len(config.regions):
            raise ValueError("Regions must have unique names and exactly one default")
        if not ip_address(config.status_listen_host).is_loopback:
            raise ValueError("Status server must bind to a loopback address")
        self.default = defaults[0]
        self.pins: dict[str, tuple[RegionState, float]] = {}
        # Waiters hold strong references until they finish; idle locks disappear.
        self.locks: WeakValueDictionary[str, asyncio.Lock] = WeakValueDictionary()
        self.status_port = config.status_listen_port

    async def lifecycle(self, _app):
        async with aiohttp.ClientSession(
            timeout=aiohttp.ClientTimeout(total=self.config.upstream_timeout),
            cookie_jar=aiohttp.DummyCookieJar(),
        ) as self.session:
            geoip = (
                maxminddb.open_database(self.config.geoip_db_path)
                if self.config.geoip_db_path else nullcontext()
            )
            with geoip as self.geoip:
                await self.probe_all()
                probe_task = asyncio.create_task(self.probe_periodically())
                status_app = web.Application()
                status_app.router.add_get("/status", self.status)
                status_runner = web.AppRunner(status_app, access_log=None)
                try:
                    await status_runner.setup()
                    await web.TCPSite(
                        status_runner, self.config.status_listen_host, self.config.status_listen_port
                    ).start()
                    self.status_port = status_runner.addresses[0][1]
                    yield
                finally:
                    probe_task.cancel()
                    try:
                        with suppress(asyncio.CancelledError):
                            await probe_task
                    finally:
                        await status_runner.cleanup()

    async def check_livekit(self, region):
        token = list_rooms_token(region.key_file)
        async with self.session.post(
            region.livekit_http_url.rstrip("/") + LIST_ROOMS_PATH,
            headers={"Authorization": f"Bearer {token}"}, json={},
            allow_redirects=False, timeout=aiohttp.ClientTimeout(total=None),
        ) as response:
            if response.status != 200:
                raise ProbeError(f"ListRooms HTTP {response.status}")
            rooms = (await response.json()).get("rooms", [])
        if not isinstance(rooms, list):
            raise ProbeError("Invalid ListRooms response")
        active = {}
        for room in rooms:
            name = room["name"]
            count = room.get("num_participants", room.get("numParticipants", 0))
            if not isinstance(name, str) or type(count) is not int or count < 0:
                raise ProbeError("Invalid ListRooms response")
            active[name] = count
        return active

    async def check_jwt(self, region):
        async with self.session.get(
            region.jwt_url.rstrip("/") + "/healthz",
            allow_redirects=False, timeout=aiohttp.ClientTimeout(total=None),
        ) as response:
            if not 200 <= response.status < 300:
                raise ProbeError(f"JWT healthz HTTP {response.status}")

    async def check_media(self, region):
        if region.media_tcp_host:
            _, writer = await asyncio.open_connection(region.media_tcp_host, region.media_tcp_port)
            writer.close()
            await writer.wait_closed()

    async def run_probe(self, check, region, label):
        try:
            async with asyncio.timeout(self.config.probe_timeout):
                return await check(region), None
        except ProbeError as exc:
            return None, str(exc)
        except (
            aiohttp.ClientError, OSError, ValueError, TypeError, AttributeError, KeyError, RecursionError,
        ) as exc:
            # Do not expose upstream URLs, bodies, room names or connection addresses.
            return None, f"{label}: {type(exc).__name__}"

    async def probe(self, state):
        region = state.config
        (active, livekit_error), (_, jwt_error), (_, media_error) = await asyncio.gather(
            self.run_probe(self.check_livekit, region, "ListRooms"),
            self.run_probe(self.check_jwt, region, "JWT healthz"),
            self.run_probe(self.check_media, region, "Media TCP"),
        )
        if livekit_error is not None:
            state.consecutive_failures += 1
            if state.consecutive_failures >= self.config.fail_threshold:
                state.livekit_ok = False
        else:
            state.active_rooms = active
            state.participants = sum(active.values())
            state.livekit_ok = True
            state.consecutive_failures = 0
            state.last_probe_ok_ts = time.time()

        state.jwt_ok = jwt_error is None
        if media_error is not None:
            state.media_consecutive_failures += 1
            if state.media_consecutive_failures >= self.config.fail_threshold:
                state.media_ok = False
        else:
            state.media_ok = True
            state.media_consecutive_failures = 0
        state.last_error = "; ".join(error for error in (livekit_error, jwt_error, media_error) if error) or None

    async def probe_all(self):
        await asyncio.gather(*(self.probe(region) for region in self.regions.values()))
        self.prune_pins()

    async def probe_periodically(self):
        while True:
            await asyncio.sleep(self.config.probe_interval)
            await self.probe_all()

    def prune_pins(self):
        now = time.monotonic()
        self.pins = {
            alias: (region, deadline)
            for alias, (region, deadline) in self.pins.items()
            if deadline > now and region.ready and self.active_owner(alias) is None
        }

    def coordinates(self, request):
        if self.geoip is None:
            return None
        raw_ip = request.headers.get("X-Real-Ip", request.remote or "").strip()
        try:
            address = ip_address(raw_ip)
            if not address.is_global or address.is_multicast:
                return None
            record = self.geoip.get(str(address)) or {}
        except ValueError:
            return None
        location = record.get("location") or {}
        lat, lon = location.get("latitude"), location.get("longitude")
        if isinstance(lat, (int, float)) and isinstance(lon, (int, float)):
            return lat, lon
        return None

    def active_owner(self, alias):
        # A media outage keeps occupied calls sticky, but not empty rooms.
        return max(
            (
                r for r in self.regions.values()
                if r.livekit_ok and alias in r.active_rooms and (r.media_ok or r.active_rooms[alias] > 0)
            ),
            key=lambda r: (r.active_rooms[alias], r.config.default),
            default=None,
        )

    def select_new_room(self, request):
        ready = [r for r in self.regions.values() if r.ready]
        eligible = [r for r in ready if r.participants < r.config.max_participants]
        if eligible and (coords := self.coordinates(request)) is not None:
            return min(eligible, key=lambda r: (haversine(*coords, r.config), not r.config.default))
        choices = eligible or ready
        return self.default if self.default in choices else next(iter(choices), None)

    def fallback_issuer(self):
        if self.default.jwt_ok:
            return self.default
        return next((r for r in self.regions.values() if r.jwt_ok), self.default)

    async def forward(self, region, request, body):
        names = REQUEST_HEADERS + (PREFLIGHT_HEADERS if request.method == "OPTIONS" else ())
        headers = {name: request.headers[name] for name in names if name in request.headers}
        url = URL(region.config.jwt_url.rstrip("/") + request.rel_url.raw_path_qs, encoded=True)
        try:
            async with self.session.request(
                request.method, url, data=body or None, headers=headers,
                allow_redirects=False, auto_decompress=False,
                skip_auto_headers=("Accept", "Accept-Encoding", "Content-Type", "User-Agent"),
            ) as upstream:
                excluded = HOP_BY_HOP | {
                    field.strip().lower()
                    for value in upstream.headers.getall("Connection", [])
                    for field in value.split(",")
                }
                response_headers = CIMultiDict(
                    (name, value) for name, value in upstream.headers.items() if name.lower() not in excluded
                )
                return web.Response(status=upstream.status, body=await upstream.read(), headers=response_headers)
        except TimeoutError:
            return web.Response(status=504, headers=ERROR_CORS_HEADERS)
        except aiohttp.ClientError:
            return web.Response(status=502, headers=ERROR_CORS_HEADERS)

    async def token(self, request):
        body = await read_body(request)
        alias = room_alias(request.path, body)
        if alias is None:
            return await self.forward(self.fallback_issuer(), request, body)
        if (owner := self.active_owner(alias)) is None:
            async with self.locks.setdefault(alias, asyncio.Lock()):
                if (owner := self.active_owner(alias)) is None:
                    return await self.place_room(alias, request, body)
        # Inventory owns the room even when its issuer cannot mint tokens.
        if not owner.jwt_ok:
            raise web.HTTPServiceUnavailable(headers=ERROR_CORS_HEADERS)
        response = await self.forward(owner, request, body)
        if 500 <= response.status < 600:
            response.set_status(503)
        return response

    async def place_room(self, alias, request, body):
        pin = self.pins.get(alias)
        if pin and pin[1] > time.monotonic() and pin[0].ready:
            region = pin[0]
        else:
            self.pins.pop(alias, None)
            region = self.select_new_room(request)
            if region is None:
                raise web.HTTPServiceUnavailable(headers=ERROR_CORS_HEADERS)

        response = await self.forward(region, request, body)
        if (
            region is not self.default and self.default.ready
            and 500 <= response.status < 600 and self.active_owner(alias) is None
        ):
            self.pins.pop(alias, None)
            LOG.warning("JWT upstream %s failed (%d); retrying default", region.config.name, response.status)
            region = self.default
            response = await self.forward(region, request, body)
        # Bridge initial creation until ListRooms sees it, without renewing the pin on joins.
        if 200 <= response.status < 300 and region.ready and self.active_owner(alias) is None:
            self.pins.setdefault(alias, (region, time.monotonic() + self.config.room_cache_ttl))
        return response

    async def fallback(self, request):
        # /delegate_delayed_leave and /sfu_webhook intentionally return 404 for POST (not wired here).
        if request.method != "OPTIONS" or request.path == "/status":
            raise web.HTTPNotFound()
        body = await read_body(request)
        return await self.forward(self.fallback_issuer(), request, body)

    async def status(self, _request):
        self.prune_pins()
        return web.json_response({
            "regions": {
                name: {
                    **r.health(),
                    "default": r.config.default,
                    "participants": r.participants,
                    "max_participants": r.config.max_participants,
                    "active_room_count": len(r.active_rooms),
                    "consecutive_failures": r.consecutive_failures,
                    "media_consecutive_failures": r.media_consecutive_failures,
                    "last_probe_ok_ts": r.last_probe_ok_ts,
                    "last_error": r.last_error,
                }
                for name, r in self.regions.items()
            },
            "pinned_room_count": len(self.pins),
        })

    async def healthz(self, _request):
        ready = any(r.ready for r in self.regions.values())
        return web.json_response({
            "status": "ok" if ready else "unavailable",
            "regions": {name: r.health() for name, r in self.regions.items()},
        }, status=200 if ready else 503, headers=None if ready else ERROR_CORS_HEADERS)


def create_app(router):
    app = web.Application()
    app.cleanup_ctx.append(router.lifecycle)
    app.router.add_post("/sfu/get", router.token)
    app.router.add_post("/get_token", router.token)
    app.router.add_get("/healthz", router.healthz)
    app.router.add_route("*", "/{tail:.*}", router.fallback)
    return app


def main():
    logging.basicConfig(level=logging.INFO)
    config = Config.from_environment()
    web.run_app(create_app(Router(config)), host=config.listen_host, port=config.listen_port, access_log=None)


if __name__ == "__main__":
    main()
