using Toybox.Lang as Lang;
using Toybox.Math as Math;

// Reine Fortschritts-Logik der Uhr (COURSE_FORMAT.md): sucht nur im Fenster
// VOR der letzten Position, liefert gematchten Index + Abstand zur Linie.
// In M4 mit Position-Events + ActivityRecording verdrahtet.
class CourseTracker {

    var points as Array<Number>;     // flach: [latE6, lonE6, cumM, ...]
    var lastIndex as Number = 0;

    function initialize(coursePoints as Array<Number>) {
        points = coursePoints;
        lastIndex = 0;
    }

    function pointCount() as Number {
        return points.size() / 3;
    }

    // Abstand (m, quadratisch genähert) von latE6/lonE6 zu Punkt i (nur E-W/N-S-Anteil).
    function distanceSquaredTo(i as Number, latE6 as Number, lonE6 as Number) as Float {
        var base = i * 3;
        var dLatM = (points[base] - latE6) * 0.11132;
        var cosLat = Math.cos((latE6 / 1000000.0) * Math.PI / 180.0);
        var dLonM = (points[base + 1] - lonE6) * 0.11132 * cosLat;
        return dLatM * dLatM + dLonM * dLonM;
    }

    // Nächsten Punkt im Vorwärts-Fenster suchen; liefert [index, abstandM].
    function matchPosition(latE6 as Number, lonE6 as Number) as Array {
        var endIdx = lastIndex + 60;
        var maxIdx = pointCount() - 1;
        if (endIdx > maxIdx) { endIdx = maxIdx; }
        var bestIdx = lastIndex;
        var bestDist = 1e12;
        for (var i = lastIndex; i <= endIdx; i++) {
            var d = distanceSquaredTo(i, latE6, lonE6);
            if (d < bestDist) { bestDist = d; bestIdx = i; }
        }
        // Weit daneben (> 40 m): global suchen (z. B. nach Abkürzung unterwegs)
        if (bestDist > 1600.0) {
            for (var i = 0; i <= maxIdx; i++) {
                var d = distanceSquaredTo(i, latE6, lonE6);
                if (d < bestDist) { bestDist = d; bestIdx = i; }
            }
        }
        lastIndex = bestIdx;
        return [bestIdx, Math.sqrt(bestDist)];
    }

    function cumulativeAt(i as Number) as Number {
        return points[i * 3 + 2];
    }

    function remainingMeters(totalM as Number) as Number {
        var rest = totalM - cumulativeAt(lastIndex);
        return (rest > 0) ? rest : 0;
    }
}
