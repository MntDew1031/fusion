#!/usr/bin/env python3
"""Disposable owner route fixture for the Mac debug preview."""

import argparse
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import ssl
from threading import Lock
from uuid import UUID, uuid4
from zoneinfo import ZoneInfo

PROTOCOL = "account-raven-morning-brief-v1"
LIVE_PROTOCOL = "account-raven-morning-brief-v2"
ENDPOINT = "/api/native/v1/account-raven/morning-brief"
AGENTS_ENDPOINT = "/api/native/v1/account-raven/agents"
BEARER = "Bearer fusion-morning-brief-loopback"
PICTURE_BEARER = "Bearer fna1_" + "A" * 43
NODE = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
CARDS = ("news", "weather")
MAX_BODY = 1_024
KEEP_FOR = timedelta(hours=48)
SETUP_WINDOW_S = 5 * 60
NOT_SET_UP = "This card isn’t set up."
SOURCE_FAILURE = {
    "source_unavailable": "The source was unavailable.",
    "invalid_response": "The source returned an unreadable response.",
    "outside_coverage": "The source doesn’t cover this location.",
}


class RequestError(Exception):
    def __init__(self, status, code):
        self.status = status
        self.code = code


def check(condition):
    if not condition:
        raise RequestError(400, "invalid_request")


def integer(value, low, high):
    return type(value) is int and low <= value <= high


def unique_keys(pairs):
    result = dict(pairs)
    check(len(result) == len(pairs))
    return result


def validate_schedule(schedule):
    check(type(schedule) is dict and set(schedule) == {"hour", "minute", "timeZone"})
    check(integer(schedule["hour"], 0, 23) and integer(schedule["minute"], 0, 59))
    zone = schedule["timeZone"]
    check(type(zone) is str and re.fullmatch(r"[A-Za-z][A-Za-z0-9_+/-]{0,63}", zone))
    try:
        ZoneInfo(zone)
    except (KeyError, ValueError):
        check(False)


def validate_mutation(body, live=False):
    check(type(body) is dict and body.get("card") in CARDS)
    action = body.get("action")
    card = body["card"]
    check(not live or card == "weather")
    fields = {"action", "card", "revision"}
    revision = body.get("revision")
    check(type(revision) is str)
    try:
        is_uuid = str(UUID(revision)) == revision.lower()
    except ValueError:
        is_uuid = False
    if action in ("configure", "reschedule"):
        if not live or action == "reschedule" or "schedule" in body:
            fields.add("schedule")
        if action == "configure":
            fields.add("nodeId")
            if card == "weather":
                fields.add("point")
        check(set(body) == fields)
        check(is_uuid or re.fullmatch(r"(?:[a-f0-9]{32}|setup-[0-9]{1,14})", revision))
        if "schedule" in fields:
            validate_schedule(body["schedule"])
    else:
        check(action in ("pause", "resume", "remove") and set(body) == fields and is_uuid)
    if action == "configure":
        if body["nodeId"] != NODE:
            raise RequestError(403, "access_denied")
        if card == "weather":
            point = body["point"]
            check(type(point) is dict and set(point) == {"latitudeE2", "longitudeE2", "provider"})
            check(integer(point["latitudeE2"], -9000, 9000) and integer(point["longitudeE2"], -18000, 18000))
            check(point["provider"] in (("nws",) if live else ("nws", "met-no")))
    return body


def iso(value):
    return value.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def instant(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def initial_revision(now):
    return f"setup-{int(now.timestamp()) // SETUP_WINDOW_S}"


def blank(revision=None):
    return dict(enabled=False, revision=revision, nodeId=None, schedule=None, result=None, lastAttemptAt=None)


class Fixture:
    def __init__(self, args):
        self.args = args
        self.lock = Lock()
        self.cards = {card: blank() for card in CARDS}
        self.points = {}
        self.claim_until = {}
        self.removed_until = {}
        self.conflict_once = args.conflict_once
        if args.seed_results or args.seed_status:
            now = datetime.now(timezone.utc)
            expires = now + timedelta(seconds=args.expires_in)
            published = expires - KEEP_FOR
            attempt = published - timedelta(seconds=1)
            if args.attempt_expires_in is not None:
                attempt = now + timedelta(seconds=args.attempt_expires_in) - KEEP_FOR
            values = {
                "news": {
                    "kind": "news",
                    "items": [{
                        "title": "A fixture library lends its first hundred tools",
                        "author": "Sample Reporter",
                        "country": "Sample Country",
                        "license": "CC-BY-3.0",
                        "url": f"https://globalvoices.org/{published:%Y/%m/%d}/sample-library/",
                        "publishedAt": iso(published - timedelta(hours=1)),
                    }],
                },
                "weather": {
                    "kind": "weather",
                    "provider": "nws",
                    "temperatureC": 8,
                    "highC": 10,
                    "lowC": 4,
                    "summary": "Sample forecast with light clouds",
                    "observedAt": iso(published - timedelta(minutes=15)),
                    "validAt": iso(published + timedelta(hours=2)),
                },
            }
            if args.seed_status == "empty-news":
                values["news"]["items"] = []
            elif args.seed_status == "source-unavailable":
                values["weather"] = {"kind": "unavailable", "reason": "source_unavailable"}
            self.points["weather"] = {"latitudeE2": 4481, "longitudeE2": -12072, "provider": "nws"}
            for card in (("weather",) if args.live else CARDS):
                self.cards[card] = dict(
                    enabled=True, revision=str(uuid4()), nodeId=NODE,
                    schedule=dict(hour=7, minute=0, timeZone="America/New_York"),
                    result=dict(day=published.date().isoformat(), publishedAt=iso(published),
                                expiresAt=iso(expires), value=values[card]),
                    lastAttemptAt=iso(attempt),
                )
            if args.seed_status in ("waiting", "no-result"):
                self.cards["weather"]["result"] = None
            if args.seed_status == "waiting":
                self.claim_until["weather"] = attempt + timedelta(minutes=2)

    def sweep(self, now):
        for card in CARDS:
            deletion_expiry = self.removed_until.get(card)
            if deletion_expiry is not None and deletion_expiry <= now:
                self.cards[card] = blank()
                self.removed_until.pop(card)
            stored = self.cards[card]
            result = stored["result"]
            if result and instant(result["expiresAt"]) <= now:
                stored["result"] = None
            attempt = stored["lastAttemptAt"]
            if attempt and instant(attempt) + KEEP_FOR <= now:
                stored["lastAttemptAt"] = None

    def no_result_reason(self, card, now):
        stored = self.cards[card]
        if stored["result"]:
            value = stored["result"]["value"]
            return SOURCE_FAILURE[value["reason"]] if value["kind"] == "unavailable" else None
        if stored["nodeId"] is None:
            return NOT_SET_UP
        if not stored["enabled"]:
            return "This card is paused."
        if self.claim_until.get(card, now) > now:
            return "Waiting for the Node to return a result."
        return "The Node didn’t return a result." if stored["lastAttemptAt"] else "No recent attempt."

    def handle(self, body, protocol):
        now = datetime.now(timezone.utc)
        live = protocol == LIVE_PROTOCOL
        self.sweep(now)
        if body is not None:
            self.change(body, now)
        cards = {}
        for card, stored in self.cards.items():
            cards[card] = dict(stored)
            if stored["revision"] is None:
                cards[card]["revision"] = initial_revision(now)
            if self.args.older_contract:
                cards[card].pop("lastAttemptAt")
            else:
                cards[card]["noResultReason"] = self.no_result_reason(card, now)
        if live:
            cards["news"]["noResultReason"] = "Good news is paused during this weather-only pilot."
            weather = cards["weather"]
            result = weather["result"]
            has_weather = result is not None and result["value"]["kind"] == "weather"
            weather_delivery = self.args.live_weather_delivery if weather["nodeId"] else "unknown"
            hourly = weather_delivery == "hourly"
            due = max(now, instant(result["publishedAt"]) + timedelta(hours=1)) if has_weather else now
            weather.update(
                schedule=None, delivery="hourly", dailySchedule=weather["schedule"],
                weatherDelivery=weather_delivery, refresh="idle",
                nextAttemptAt=iso(due) if hourly and weather["enabled"] else None,
                basis=(self.args.live_weather_basis if hourly else "legacy") if has_weather else None,
                forecastSummary="Sample clouds clearing by evening" if hourly and has_weather else None,
            )
        return dict(protocol=protocol, cards=cards)

    def agents(self, protocol):
        node = dict(id=NODE, name="Sample Node", status="online", models=[], defaultModelId=None)
        if self.args.live and protocol == LIVE_PROTOCOL:
            node["weatherDelivery"] = self.args.live_weather_delivery
        return dict(agents=[node])

    def change(self, body, now):
        card = body["card"]
        entry = self.cards[card]
        action = body["action"]
        if action == "reschedule" and self.args.older_contract:
            raise RequestError(400, "invalid_request")
        revision = entry["revision"]
        accepted = (
            {revision} if revision is not None else
            {initial_revision(now), initial_revision(now - timedelta(seconds=SETUP_WINDOW_S))}
        )
        if body["revision"] not in accepted:
            raise RequestError(409, "morning_brief_conflict")
        if action == "reschedule" and entry["nodeId"] is None:
            raise RequestError(409, "morning_brief_conflict")
        next_revision = str(uuid4())
        if self.conflict_once:
            self.conflict_once = False
            entry["revision"] = next_revision
            if entry["schedule"] is None:
                self.removed_until[card] = now + KEEP_FOR
            raise RequestError(409, "morning_brief_conflict")
        self.claim_until.pop(card, None)
        if action == "configure":
            point = body.get("point")
            if entry["nodeId"] != body["nodeId"] or self.points.get(card) != point:
                entry["result"] = None
                entry["lastAttemptAt"] = None
            if point is not None:
                self.points[card] = point
            self.removed_until.pop(card, None)
            schedule = body.get("schedule") or entry["schedule"] or dict(hour=7, minute=0, timeZone="UTC")
            entry.update(enabled=True, revision=next_revision, nodeId=body["nodeId"], schedule=schedule)
        elif action == "reschedule":
            entry.update(revision=next_revision, schedule=body["schedule"])
        elif action == "remove":
            self.points.pop(card, None)
            self.cards[card] = blank(next_revision)
            self.removed_until[card] = now + KEEP_FOR
        else:
            entry.update(enabled=action == "resume", revision=next_revision)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def setup(self):
        self.request.settimeout(5)
        super().setup()

    def do_GET(self):
        self.route(False)

    def do_POST(self):
        self.route(True)

    def reply(self, status, payload, content_type="application/json"):
        data = json.dumps(payload).encode() if content_type == "application/json" else payload
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def mutate_body(self, live):
        raw_length = self.headers.get("Content-Length", "")
        check(not self.headers.get("Transfer-Encoding") and re.fullmatch(r"[0-9]{1,4}", raw_length))
        length = int(raw_length)
        check(0 < length <= MAX_BODY and self.headers.get_content_type() == "application/json")
        raw = self.rfile.read(length)
        check(len(raw) == length)
        try:
            body = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_keys)
            return validate_mutation(body, live=True) if live else validate_mutation(body)
        except (ValueError, RecursionError):
            raise RequestError(400, "invalid_request")

    def route(self, post):
        fixture = self.server.fixture
        brief_protocol = self.headers.get("X-Fusion-Raven-Morning-Brief")
        request = None
        content_type = "application/json"
        try:
            agents = self.path == AGENTS_ENDPOINT and not post
            if self.path.split("?", 1)[0] != ENDPOINT and not agents:
                raise RequestError(404, "not_found")
            if fixture.args.old_server and not agents:
                status, response, content_type = 404, b"Not Found", "text/plain"
            else:
                accepts_live = fixture.args.live and brief_protocol == LIVE_PROTOCOL
                if not agents and (fixture.args.unavailable or (brief_protocol != PROTOCOL and not accepts_live)):
                    raise RequestError(404, "morning_brief_unavailable")
                check(agents or self.path == ENDPOINT)
                bearer = PICTURE_BEARER if fixture.args.picture_proof else BEARER
                if self.headers.get("Authorization") != bearer:
                    raise RequestError(401, "invalid_token")
                protocol = self.headers.get("X-Fusion-Native-Protocol")
                if protocol is not None and protocol != "1":
                    raise RequestError(426, "protocol_upgrade_required")
                origin = self.headers.get("Origin")
                if origin is not None and origin != f"https://127.0.0.1:{self.server.server_port}":
                    raise RequestError(403, "access_denied")
                request = self.mutate_body(accepts_live) if post else None
                with fixture.lock:
                    response = fixture.agents(brief_protocol) if agents else fixture.handle(request, brief_protocol)
                status = 200
        except RequestError as error:
            detail = {"code": error.code}
            if brief_protocol == LIVE_PROTOCOL and error.status == 404 and error.code == "morning_brief_unavailable":
                detail["message"] = "Morning Brief is unavailable."
            status, response = error.status, {"error": detail}
        entry = {"method": self.command, "status": status, "body": request}
        if fixture.args.picture_proof:
            entry.update(path=self.path, protocol=brief_protocol)
        with fixture.lock:
            with fixture.args.journal.open("a") as journal:
                journal.write(json.dumps(entry) + "\n")
        self.reply(status, response, content_type)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cert", required=True, type=Path)
    parser.add_argument("--key", required=True, type=Path)
    parser.add_argument("--ready-file", required=True, type=Path)
    parser.add_argument("--journal", required=True, type=Path)
    availability = parser.add_mutually_exclusive_group()
    availability.add_argument("--old-server", action="store_true")
    availability.add_argument("--unavailable", action="store_true")
    availability.add_argument("--older-contract", action="store_true")
    availability.add_argument("--live", action="store_true")
    parser.add_argument("--picture-proof", action="store_true")
    parser.add_argument("--live-weather-delivery", choices=("hourly", "daily", "unknown"), default="hourly")
    parser.add_argument("--live-weather-basis", choices=("station", "hourly_forecast"), default="station")
    parser.add_argument("--conflict-once", action="store_true")
    seed = parser.add_mutually_exclusive_group()
    seed.add_argument("--seed-results", action="store_true")
    seed.add_argument("--seed-status", choices=("waiting", "no-result", "source-unavailable", "empty-news"))
    parser.add_argument("--expires-in", type=int, default=int(KEEP_FOR.total_seconds()))
    parser.add_argument("--attempt-expires-in", type=int)
    args = parser.parse_args()
    if not 0 <= args.expires_in <= int(KEEP_FOR.total_seconds()):
        parser.error("--expires-in must be between 0 and 172800")
    if args.attempt_expires_in is not None and not 0 <= args.attempt_expires_in <= int(KEEP_FOR.total_seconds()):
        parser.error("--attempt-expires-in must be between 0 and 172800")
    os.umask(0o077)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(args.cert, args.key)
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.fixture = Fixture(args)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        with args.ready_file.open("x") as ready:
            ready.write(f"{server.server_port}\n")
        server.serve_forever()


if __name__ == "__main__":
    main()
