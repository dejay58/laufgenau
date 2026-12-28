import Foundation

/// Kodiert eine Route für die Vivoactive 5 exakt nach
/// `garmin/COURSE_FORMAT.md`: nur Ganzzahlen, flache Arrays.
/// - points: [latE6, lonE6, cumM, …] (max. 500 Punkte, vereinfacht)
/// - turns:  [pointIndex, dirCode, …]
struct GarminCourseEncoder {

    struct Payload {
        var courseId: String
        var totalMeters: Int
        var points: [Int]
        var turns: [Int]
    }

    func encode(_ candidate: RouteCandidate) -> Payload {
        let stride = max(1, candidate.polyline.count / 500)
        var simplified: [GeoPoint] = []
        var cumDistances: [Double] = []
        var running = 0.0

        for (index, point) in candidate.polyline.enumerated() {
            if index > 0 {
                running += haversineMeters(candidate.polyline[index - 1], point)
            }
            if index % stride == 0 || index == candidate.polyline.count - 1 {
                simplified.append(point)
                cumDistances.append(running)
            }
        }

        var flatPoints: [Int] = []
        flatPoints.reserveCapacity(simplified.count * 3)
        for (i, point) in simplified.enumerated() {
            flatPoints.append(Int((point.latitude * 1_000_000).rounded()))
            flatPoints.append(Int((point.longitude * 1_000_000).rounded()))
            flatPoints.append(Int(cumDistances[i].rounded()))
        }

        var flatTurns: [Int] = []
        for maneuver in candidate.maneuvers {
            flatTurns.append(maneuver.pointIndex / stride)
            flatTurns.append(maneuver.kind.rawValue)
        }

        return Payload(
            courseId: Self.courseId(for: candidate),
            totalMeters: Int(candidate.distanceMeters.rounded()),
            points: flatPoints,
            turns: flatTurns
        )
    }

    /// Stabiles Id aus der Geometrie: dieselbe Route → dieselbe Id
    /// (Uhr/App erkennen "Kurs schon auf der Uhr").
    static func courseId(for candidate: RouteCandidate) -> String {
        var hash = 5381
        for point in candidate.polyline {
            // ACHTUNG: &* (nicht * in Klammern!) — sonst Overflow-Trap im CI-Test.
            hash = (hash &* 33) &+ Int(point.latitude * 1e5)
            hash = (hash &* 33) &+ Int(point.longitude * 1e5)
        }
        return "lg-\(hash.magnitude)"
    }
}
