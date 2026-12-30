import Foundation

/// Ergebnis der Runden-Prüfung nach der Nutzer-Definition: Eine echte Runde
/// kreuzt ihre eigene Strecke nicht und läuft nicht auf demselben Weg zurück.
/// Start und Ziel dürfen bis zu `loopEndToleranceMeters` auseinanderliegen.
///
/// Die Messung selbst steckt in `LoopGeometry` (geometrisch exakt, mit
/// Raumindex statt 3-m-Raster). Diese Datei hält die stabile API für
/// `RouteScorer`, `SavedRoutesStore` und die Tests.
struct LoopAnalysis: Equatable, Sendable {
    /// Anzahl der Stellen, an denen die Strecke auf demselben Weg zurückläuft
    /// (deckt „Straße doppelt laufen“ und echte Kehrtwendungen ab).
    var repeatedEdgeCount: Int = 0
    /// Anzahl echter Selbstkreuzungen (dieselbe Stelle zweimal).
    var revisitedCellCount: Int = 0
    var isSimpleLoop: Bool = true
    var startEndGapMeters: Double = 0
    var selfIntersectionCount: Int = 0
    /// Zusätzlich: Rücklauf-Stellen getrennt ausgewiesen.
    var retraceCount: Int = 0
    /// Fläche der Runde (m²); klein = degenerierter Hin-und-Rückweg.
    var areaSquareMeters: Double = 0

    init(
        repeatedEdgeCount: Int = 0,
        revisitedCellCount: Int = 0,
        isSimpleLoop: Bool = true,
        startEndGapMeters: Double = 0,
        selfIntersectionCount: Int = 0,
        retraceCount: Int = 0,
        areaSquareMeters: Double = 0
    ) {
        self.repeatedEdgeCount = repeatedEdgeCount
        self.revisitedCellCount = revisitedCellCount
        self.isSimpleLoop = isSimpleLoop
        self.startEndGapMeters = startEndGapMeters
        self.selfIntersectionCount = selfIntersectionCount
        self.retraceCount = retraceCount
        self.areaSquareMeters = areaSquareMeters
    }

    func isValidLoop(maxStartEndGapMeters: Double) -> Bool {
        isSimpleLoop && startEndGapMeters <= maxStartEndGapMeters
    }
}

enum LoopAnalyzer {
    /// Prüft die Polyline auf Rückläufe (dieselbe Straße zweimal) und
    /// Selbstkreuzungen (dieselbe Stelle zweimal).
    static func analyze(polyline: [GeoPoint], stepMeters: Double = 8) -> LoopAnalysis {
        let quality = LoopGeometry.quality(of: polyline)
        return LoopAnalysis(
            repeatedEdgeCount: quality.retraces,
            revisitedCellCount: quality.selfIntersections,
            isSimpleLoop: quality.isSimpleLoop,
            startEndGapMeters: quality.endGapMeters,
            selfIntersectionCount: quality.selfIntersections,
            retraceCount: quality.retraces,
            areaSquareMeters: quality.areaSquareMeters
        )
    }
}
