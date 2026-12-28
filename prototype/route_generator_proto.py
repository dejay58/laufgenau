#!/usr/bin/env python3
"""LaufGenau M0-Prototyp: Loop-Generator gegen echte OSM-Fussrouten testen.

Spiegelt exakt den Swift-Kern (RouteGenerator): Ellipsen-Wegpunkte um den
Start, Bisektions-Kalibrierung auf die geroutete Distanz, dann Hoehenaus-
wertung via Valhalla /height (DEM). Endpunkte: OSRM routed-foot (public),
Valhalla public — nur fuer den Prototyp, Volumen klein (~30 Requests).
"""
import json, math, time, urllib.request

OSRM = "https://routing.openstreetmap.de/routed-foot/route/v1/driving/{coords}?overview=full&steps=true&geometries=geojson"
HEIGHT = "https://valhalla1.openstreetmap.de/height"
TARGET_M = 5000.0
TOL_M = TARGET_M * 0.005          # ±0,5 % = ±25 m
LOCATIONS = {
    "Prater (flach)":       (48.2180, 16.3930),
    "Schoenbrunn (hügelig)": (48.1845, 16.3110),
}
HEADINGS = [30, 150, 270]

def http_json(url, payload=None):
    data = json.dumps(payload).encode() if payload else None
    req = urllib.request.Request(url, data=data,
            headers={"Content-Type": "application/json", "User-Agent": "LaufGenau-Prototyp/0.1"})
    with urllib.request.urlopen(req, timeout=40) as r:
        return json.loads(r.read().decode())

def haversine(a, b):
    r = 6371000.0
    dlat = math.radians(b[0]-a[0]); dlon = math.radians(b[1]-a[1])
    h = (math.sin(dlat/2)**2 + math.cos(math.radians(a[0]))*math.cos(math.radians(b[0]))*math.sin(dlon/2)**2)
    return 2*r*math.asin(min(1.0, math.sqrt(h)))

def polyline_length(pts):
    return sum(haversine(pts[i-1], pts[i]) for i in range(1, len(pts)))

def offset(start, east_km, north_km):
    dlat = north_km/111.32
    dlon = east_km/(111.32*math.cos(math.radians(start[0])))
    return (start[0]+dlat, start[1]+dlon)

def bearing(a, b):
    dlon = math.radians(b[1]-a[1]); lat1 = math.radians(a[0]); lat2 = math.radians(b[0])
    y = math.sin(dlon)*math.cos(lat2)
    x = math.cos(lat1)*math.sin(lat2)-math.sin(lat1)*math.cos(lat2)*math.cos(dlon)
    d = math.degrees(math.atan2(y, x))
    return d+360 if d < 0 else d

def route_through(waypoints):
    coords = ";".join(f"{lon:.6f},{lat:.6f}" for lat, lon in waypoints)
    resp = http_json(OSRM.format(coords=coords))
    if resp.get("code") != "Ok" or not resp.get("routes"):
        raise RuntimeError(f"OSRM-Fehler: {resp.get('code')}")
    route = resp["routes"][0]
    pts = [(lat, lon) for lon, lat in route["geometry"]["coordinates"]]
    return pts, route["distance"]

def intermediate_waypoints(start, radius_km, heading_deg, count=3):
    pts = []
    for i in range(1, count+1):
        t = math.radians(heading_deg + i*360.0/(count+1))
        pts.append(offset(start, radius_km*math.cos(t), radius_km*0.8*math.sin(t)))
    return sorted(pts, key=lambda p: bearing(start, p))

def generate_loop(start, heading_deg, target_m=TARGET_M, max_iter=8):
    radius_km = target_m/(2*math.pi)*1.27/1000.0
    low, high, best, best_len = 0.5, 1.8, None, None
    for it in range(1, max_iter+1):
        scale = (low+high)/2
        wps = intermediate_waypoints(start, radius_km*scale, heading_deg) + [start]
        pts, length = route_through(wps)
        print(f"    Iter {it}: scale={scale:.3f} geroutet={length:7.1f} m (Ziel {target_m:.0f})")
        best, best_len = pts, length
        if abs(length-target_m) <= TOL_M:
            return pts, length, it, True
        if length < target_m: low = scale
        else: high = scale
        time.sleep(0.3)
    return best, best_len, max_iter, False

def resample(pts, step_m=25.0):
    out, acc = [pts[0]], 0.0
    for i in range(1, len(pts)):
        acc += haversine(pts[i-1], pts[i])
        if acc >= step_m:
            out.append(pts[i]); acc = 0.0
    if out[-1] != pts[-1]: out.append(pts[-1])
    return out

def elevations(pts):
    shape = [{"lat": lat, "lon": lon} for lat, lon in resample(pts)]
    resp = http_json(HEIGHT, {"shape": shape, "range_height": True})
    h = resp.get("height") or resp.get("heights") or []
    if len(h) != len(shape):   # Fallback-Keys tolerieren
        raise RuntimeError(f"/height Antwort unerwartet: {str(resp)[:200]}")
    return [float(x) for x in h]

def gain_stats(h):
    raw_gain = sum(max(0.0, h[i]-h[i-1]) for i in range(1, len(h)))
    # geglaettet (5-Punkt-Mittel) + nur Anstiege > 2 m zaehlen (DEM-Rauschen)
    sm = [sum(h[max(0,i-2):i+3])/len(h[max(0,i-2):i+3]) for i in range(len(h))]
    sm_gain = sum(max(0.0, sm[i]-sm[i-1]) for i in range(1, len(sm)) if sm[i]-sm[i-1] > 2.0/ max(1,len(sm)//25))
    return raw_gain, sm_gain, max(h)-min(h)

def write_gpx(path, pts, name):
    trk = "".join(f'      <trkpt lat="{lat:.6f}" lon="{lon:.6f}"/>\n' for lat, lon in pts)
    gpx = ('<?xml version="1.0" encoding="UTF-8"?>\n'
           '<gpx version="1.1" creator="LaufGenau-Prototyp" xmlns="http://www.topografix.com/GPX/1/1">\n'
           f'  <trk><name>{name}</name><trkseg>\n{trk}  </trkseg></trk>\n</gpx>\n')
    open(path, "w").write(gpx)

results = []
for loc_name, start in LOCATIONS.items():
    print(f"\n== {loc_name} — Start {start}, Ziel {TARGET_M:.0f} m ==")
    candidates = []
    for heading in HEADINGS:
        print(f"  Richtung {heading}°:")
        try:
            pts, length, iters, ok = generate_loop(start, heading)
        except Exception as e:
            print(f"    FEHLER: {e}"); continue
        heights = elevations(pts)
        raw_gain, sm_gain, span = gain_stats(heights)
        c = {"location": loc_name, "heading_deg": heading, "distance_m": round(length, 1),
             "error_m": round(length-TARGET_M, 1), "in_tolerance": ok, "iterations": iters,
             "elevation_gain_raw_m": round(raw_gain, 1), "elevation_gain_smoothed_m": round(sm_gain, 1),
             "elevation_range_m": round(span, 1), "height_samples": len(heights)}
        candidates.append((abs(length-TARGET_M), c, pts))
        print(f"    -> {length:.1f} m (Fehler {length-TARGET_M:+.1f} m, {'OK' if ok else 'nicht im Korridor'}), "
              f"Höhe: Anstieg roh {raw_gain:.1f} m / geglättet {sm_gain:.1f} m, Spannweite {span:.1f} m")
        time.sleep(0.5)
    if candidates:
        candidates.sort(key=lambda x: x[0])
        _, best, best_pts = candidates[0]
        slug = loc_name.split()[0].lower()
        write_gpx(f"laufgenau/prototype/results/beste_{slug}.gpx", best_pts,
                  f"LaufGenau Prototyp {loc_name} {best['distance_m']}m")
        print(f"  BESTE: {best['distance_m']} m — GPX: prototype/results/beste_{slug}.gpx")
        results.append(best)

json.dump(results, open("laufgenau/prototype/results/ergebnisse.json", "w"), indent=2, ensure_ascii=False)
print("\nFertig. Ergebnisse: prototype/results/ergebnisse.json")
