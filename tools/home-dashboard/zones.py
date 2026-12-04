"""Zones drawn on the dashboard map.

An alert zone alerts when a drone or its pilot, by the position the drone
broadcasts in Remote ID, is inside it. A hide zone drops what nodes placed
inside it hear: nothing from them is saved, shown or alerted.
"""

import math
import threading
import time
import uuid

FORGET_S = 600
MAX_ZONES = 64
MAX_POINTS = 64
KINDS = ("alert", "hide")
TARGETS = ("drones", "pilots")


def _haversine(lat1, lon1, lat2, lon2):
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = p2 - p1, math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(min(1.0, max(0.0, a))))


def contains(z, lat, lon):
    if lat is None or lon is None or (lat == 0 and lon == 0):
        return False
    if z["shape"] == "circle":
        return _haversine(z["lat"], z["lon"], lat, lon) <= z["r"]
    pts = z["pts"]
    inside = False
    j = len(pts) - 1
    for i in range(len(pts)):
        (ai, oi), (aj, oj) = pts[i], pts[j]
        if (oi > lon) != (oj > lon) and lat < (aj - ai) * (lon - oi) / (oj - oi) + ai:
            inside = not inside
        j = i
    return inside


def _coord(v, lo, hi, what):
    f = float(v)
    if not math.isfinite(f) or not lo <= f <= hi:
        raise ValueError(f"{what} out of range")
    return round(f, 7)


def clean_zone(new, cur=None):
    if not isinstance(new, dict):
        raise ValueError("expected an object")
    out = dict(cur or {"id": uuid.uuid4().hex[:12], "name": "", "kind": "alert", "enabled": True,
                       "drones": True, "pilots": True, "created": time.time()})
    if "name" in new:
        out["name"] = str(new["name"] or "").strip()[:40]
    if "kind" in new:
        if new["kind"] not in KINDS:
            raise ValueError("kind is alert or hide")
        out["kind"] = new["kind"]
    for k in ("enabled",) + TARGETS:
        if k in new:
            out[k] = bool(new[k])
    if "shape" in new or cur is None:
        shape = new.get("shape")
        if shape == "circle":
            out.update(shape="circle", lat=_coord(new.get("lat"), -90, 90, "latitude"),
                       lon=_coord(new.get("lon"), -180, 180, "longitude"),
                       r=round(min(50000.0, max(20.0, float(new.get("r")))), 1))
            out.pop("pts", None)
        elif shape == "polygon":
            pts = new.get("pts")
            if not isinstance(pts, list) or not 3 <= len(pts) <= MAX_POINTS:
                raise ValueError(f"a shape needs 3 to {MAX_POINTS} corners")
            out["pts"] = [[_coord(p[0], -90, 90, "latitude"), _coord(p[1], -180, 180, "longitude")] for p in pts]
            out["shape"] = "polygon"
            out["lat"] = round(sum(p[0] for p in out["pts"]) / len(out["pts"]), 7)
            out["lon"] = round(sum(p[1] for p in out["pts"]) / len(out["pts"]), 7)
            out.pop("r", None)
        else:
            raise ValueError("shape is circle or polygon")
    if not out["name"]:
        out["name"] = "Zone"
    return out


class Zones:
    """Zone list kept in the settings table, plus who is inside which alert zone."""

    def __init__(self, load, save):
        self._load = load
        self._save = save
        self.lock = threading.Lock()
        self.inside = {}

    def all(self):
        return list(self._load() or [])

    def put(self, data, zid=None):
        with self.lock:
            zones = self.all()
            cur = next((z for z in zones if z["id"] == zid), None) if zid else None
            if zid and cur is None:
                raise KeyError(zid)
            if cur is None and len(zones) >= MAX_ZONES:
                raise ValueError(f"at most {MAX_ZONES} zones")
            z = clean_zone(data, cur)
            zones = [z if x["id"] == z["id"] else x for x in zones] if cur else zones + [z]
            self._save(zones)
            return z

    def delete(self, zid):
        with self.lock:
            zones = self.all()
            left = [z for z in zones if z["id"] != zid]
            if len(left) == len(zones):
                return False
            self._save(left)
            self.inside = {k: v for k, v in self.inside.items() if not k.startswith(f"{zid}|")}
            return True

    def hidden(self, lat, lon):
        return any(z["enabled"] and z["kind"] == "hide" and contains(z, lat, lon) for z in self.all())

    def entered(self, subject, target, lat, lon, now=None):
        """Alert zones (watching target) that subject just entered."""
        now = time.time() if now is None else now
        if lat is None or lon is None or (lat == 0 and lon == 0):
            return []
        here = [z for z in self.all()
                if z["enabled"] and z["kind"] == "alert" and z.get(target) and contains(z, lat, lon)]
        keys = {f"{z['id']}|{subject}" for z in here}
        with self.lock:
            self.inside = {k: t for k, t in self.inside.items()
                           if now - t <= FORGET_S and (not k.endswith(f"|{subject}") or k in keys)}
            new = [z for z in here if f"{z['id']}|{subject}" not in self.inside]
            for k in keys:
                self.inside[k] = now
        return new
