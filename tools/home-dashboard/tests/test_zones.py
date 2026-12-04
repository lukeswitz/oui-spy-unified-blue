# Copyright (c) 2026 Luke Switzer
# SPDX-License-Identifier: MIT

"""Zones: shapes, entry alerts, hide zones and the /api/zones routes."""
import importlib
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import access  # noqa: E402
import zones as zm  # noqa: E402

try:
    import flask  # noqa: F401
    import flask_socketio  # noqa: F401
    HAVE_FLASK = True
except ImportError:
    HAVE_FLASK = False

CIRCLE = {"shape": "circle", "lat": 10.0, "lon": 20.0, "r": 500}
SQUARE = {"shape": "polygon", "pts": [[10.0, 20.0], [10.0, 20.01], [10.01, 20.01], [10.01, 20.0]]}


class ZoneShapes(unittest.TestCase):
    def test_circle_and_polygon_contain_only_inside(self):
        c = zm.clean_zone({**CIRCLE, "name": "Yard"})
        self.assertTrue(zm.contains(c, 10.001, 20.0))
        self.assertFalse(zm.contains(c, 10.02, 20.0))
        p = zm.clean_zone(SQUARE)
        self.assertTrue(zm.contains(p, 10.005, 20.005))
        self.assertFalse(zm.contains(p, 10.02, 20.005))
        self.assertFalse(zm.contains(p, None, 20.0))

    def test_bad_zones_are_refused(self):
        for bad in ({"shape": "circle", "lat": 91, "lon": 0, "r": 100}, {"shape": "circle", "lon": 0, "r": 100},
                    {"shape": "polygon", "pts": [[0, 0], [1, 1]]}, {"shape": "blob"}, {**CIRCLE, "kind": "loud"}):
            with self.assertRaises((ValueError, TypeError)):
                zm.clean_zone(bad)

    def test_new_zone_alerts_on_drones_and_pilots(self):
        z = zm.clean_zone(CIRCLE)
        self.assertEqual((z["kind"], z["drones"], z["pilots"], z["enabled"]), ("alert", True, True, True))


class ZoneEntry(unittest.TestCase):
    def setUp(self):
        self.saved = []
        self.z = zm.Zones(lambda: self.saved, lambda v: self.saved.__init__(v))

    def test_alerts_once_on_entry_again_after_leaving_or_forget(self):
        yard = self.z.put({**CIRCLE, "name": "Yard"})
        self.assertEqual(self.z.entered("drones|D1", "drones", 11.0, 20.0, 0), [])
        self.assertEqual([x["id"] for x in self.z.entered("drones|D1", "drones", 10.0, 20.0, 1)], [yard["id"]])
        self.assertEqual(self.z.entered("drones|D1", "drones", 10.0, 20.0, 2), [])
        self.assertEqual(self.z.entered("drones|D1", "drones", 11.0, 20.0, 3), [])
        self.assertEqual(len(self.z.entered("drones|D1", "drones", 10.0, 20.0, 4)), 1)
        self.assertEqual(len(self.z.entered("drones|D1", "drones", 10.0, 20.0, 4 + zm.FORGET_S + 1)), 1)

    def test_drone_and_pilot_inside_alert_once_each(self):
        self.z.put({**CIRCLE, "name": "Yard"})
        got = []
        for t in range(5):
            got += [("drone", x["name"]) for x in self.z.entered("drones|D1", "drones", 10.0, 20.0, t)]
            got += [("pilot", x["name"]) for x in self.z.entered("pilots|D1", "pilots", 10.001, 20.0, t)]
        self.assertEqual(got, [("drone", "Yard"), ("pilot", "Yard")])

    def test_each_zone_alerts_only_on_what_it_watches(self):
        self.z.put({**CIRCLE, "name": "Drones only", "pilots": False})
        self.z.put({**CIRCLE, "name": "Muted", "kind": "hide"})
        off = self.z.put({**CIRCLE, "name": "Off"})
        self.z.put({"enabled": False}, off["id"])
        self.assertEqual([x["name"] for x in self.z.entered("drones|D", "drones", 10.0, 20.0, 0)], ["Drones only"])
        self.assertEqual(self.z.entered("pilots|D", "pilots", 10.0, 20.0, 0), [])
        self.assertTrue(self.z.hidden(10.0, 20.0))
        self.assertFalse(self.z.hidden(12.0, 20.0))

    def test_edit_and_delete(self):
        z = self.z.put(CIRCLE)
        self.z.put({"name": "Front", "pilots": False}, z["id"])
        self.assertEqual((self.saved[0]["name"], self.saved[0]["pilots"], self.saved[0]["r"]), ("Front", False, 500))
        with self.assertRaises(KeyError):
            self.z.put({"name": "x"}, "nope")
        self.assertTrue(self.z.delete(z["id"]))
        self.assertEqual(self.saved, [])


@unittest.skipUnless(HAVE_FLASK, "flask is not installed")
class ZoneApp(unittest.TestCase):
    BASE = "http://127.0.0.1:5077"

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        old = sys.argv
        sys.argv = ["ouispymesh.py", "--demo", "--db", os.path.join(cls.tmp.name, "t.db")]
        try:
            cls.om = importlib.import_module("ouispymesh")
        finally:
            sys.argv = old
        cls.om.tokens = access.TokenStore(os.path.join(cls.tmp.name, "tok"))
        cls.client = cls.om.app.test_client()

    @classmethod
    def tearDownClass(cls):
        cls.om.mesh.stop()
        cls.tmp.cleanup()

    def setUp(self):
        self.om.store.set_setting("zones", [])
        self.om.zones.inside = {}
        self.sent = []
        self._emit = self.om.socketio.emit
        self.om.socketio.emit = lambda ev, payload=None, **kw: self.sent.append((ev, payload))

    def tearDown(self):
        self.om.socketio.emit = self._emit

    def req(self, method, path, body=None):
        return self.client.open(path, method=method, json=body, base_url=self.BASE)

    def test_api_saves_edits_and_deletes_zones(self):
        r = self.req("POST", "/api/zones", {**CIRCLE, "name": "Yard"})
        self.assertEqual(r.status_code, 200)
        zid = r.get_json()["zone"]["id"]
        self.assertEqual(self.req("POST", f"/api/zones/{zid}", {"pilots": False}).get_json()["zone"]["pilots"], False)
        self.assertEqual([z["name"] for z in self.req("GET", "/api/zones").get_json()], ["Yard"])
        self.assertEqual(self.req("POST", "/api/zones", {"shape": "circle"}).status_code, 400)
        self.assertEqual(self.req("POST", "/api/zones/nope", {"name": "x"}).status_code, 404)
        self.assertEqual(self.req("DELETE", f"/api/zones/{zid}").status_code, 200)
        self.assertEqual(self.req("GET", "/api/zones").get_json(), [])
        self.assertIn("zones", [e for e, _ in self.sent])

    def test_drone_entering_an_alert_zone_alerts_once(self):
        self.req("POST", "/api/zones", {**CIRCLE, "name": "Yard"})
        self.om.drones.feed({"mac": "AA:BB:CC:DD:EE:01", "id": "TEST1", "lat": 10.0005, "lon": 20.0,
                             "plat": 10.3, "plon": 20.0})
        self.om.drones.feed({"mac": "AA:BB:CC:DD:EE:01", "id": "TEST1", "lat": 10.0006, "lon": 20.0,
                             "plat": 10.3, "plon": 20.0})
        alerts = [p for e, p in self.sent if e == "zone_alert"]
        self.assertEqual([a["text"] for a in alerts], ["Drone TEST1 is inside Yard"])

    def test_nodes_inside_a_hide_zone_are_muted(self):
        self.req("POST", "/api/zones", {**CIRCLE, "name": "Home", "kind": "hide"})
        self.om.store.update_node("AB12", lat=10.0, lon=20.0)
        self.om.store.update_node("CD34", lat=12.0, lon=20.0)
        before = self.om.store.query_detections(limit=1)[0]
        self.om.fleet.feed_detection({"mac": "AA:BB:CC:DD:EE:02", "node": "AB12", "rssi": -50, "type": "BLE"})
        self.assertEqual(self.om.store.query_detections(limit=1)[0], before)
        self.om.fleet.feed_detection({"mac": "AA:BB:CC:DD:EE:03", "node": "CD34", "rssi": -50, "type": "BLE"})
        self.assertEqual(self.om.store.query_detections(limit=1)[0], before + 1)
        self.om.drones.feed({"mac": "AA:BB:CC:DD:EE:04", "node": "AB12", "lat": 11.0, "lon": 20.0})
        self.assertNotIn("AA:BB:CC:DD:EE:04", self.om.drones.live)
        self.om.drones.feed({"mac": "AA:BB:CC:DD:EE:05", "node": "CD34", "lat": 11.0, "lon": 20.0})
        self.assertIn("AA:BB:CC:DD:EE:05", self.om.drones.live)


if __name__ == "__main__":
    unittest.main()
