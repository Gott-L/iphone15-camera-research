import Foundation

/// Measures residual vertical motion and disparity sign without moving either eye.
enum StereoAlignment {
    struct Metrics {
        let matches: Int
        let medianVertical: Int
        let p90Vertical: Int
        let horizontalCoverage: Double
        let verticalCoverage: Double
        let correctlyOrderedFraction: Double

        var accepted: Bool {
            matches >= 30 && medianVertical < 1 && p90Vertical <= 2
                && min(horizontalCoverage, verticalCoverage) > 0.35 && correctlyOrderedFraction >= 0.9
        }

        var receipt: [String: Any] {
            ["matches": matches, "medianVerticalErrorPx": medianVertical, "p90VerticalErrorPx": p90Vertical,
             "coverageXY": [horizontalCoverage, verticalCoverage], "correctEyeOrderFraction": correctlyOrderedFraction,
             "accepted": accepted]
        }
    }

    typealias Point = SIMD2<Int>
    private static let photoOffsets = [-4, -2, 0, 2, 4]

    static func measure(_ left: [UInt8], _ right: [UInt8], width: Int, height: Int) -> Metrics {
        metrics(correspondences(left, right, width: width, height: height), width: width, height: height)
    }

    static func correspondences(_ left: [UInt8], _ right: [UInt8], width: Int, height: Int,
                                video: Bool = false) -> [(Point, Point)] {
        let images = [blur(left, width: width, height: height), blur(right, width: width, height: height)]
        let tile = video ? 10 : 36
        let horizontal = min(160, max(32, video ? width / 4 : width / 8))
        func reciprocal(_ from: Int, direction: Int, offsets: [Int], gridOffset: Int = 0) -> [(Point, Point)] {
            let radius = offsets.last!
            let patch = offsets.flatMap { y in offsets.map { y * width + $0 } }
            let points = corners(images[from], width: width, height: height, radius: radius,
                                 tileSize: tile, spacing: video ? 8 : 0, gridOffset: gridOffset)
            return images[from].withUnsafeBufferPointer { a in
                images[1-from].withUnsafeBufferPointer { b in
                    points.compactMap { point -> (Point, Point)? in
                        guard let other = match(a, to: b, at: point, width: width, height: height,
                                                offsets: patch, radius: radius, horizontal: horizontal, direction: direction),
                              let back = match(b, to: a, at: other, width: width, height: height,
                                               offsets: patch, radius: radius, horizontal: horizontal, direction: -direction),
                              max(abs(back.x - point.x), abs(back.y - point.y)) <= 1 else { return nil }
                        return (point, other)
                    }
                }
            }
        }
        guard video else { return reciprocal(0, direction: 0, offsets: photoOffsets) }
        // After rectification, near objects have positive horizontal disparity.
        // Keep independent correspondences from both viewpoints.
        var combined: [(Point, Point)] = []
        func notNear(_ a: Point, _ b: Point) -> Bool {
            let dx = a.x - b.x
            let dy = a.y - b.y
            return dx * dx + dy * dy >= 36
        }
        // A regular grid can miss corners near tile boundaries. Shift it only after the first four passes.
        for (radius, gridOffset) in [(6, 0), (4, 0), (8, 0), (10, 0), (6, 5), (4, 5)] {
            let offsets = Array(stride(from: -radius, through: radius, by: 2))
            let forward = reciprocal(0, direction: -1, offsets: offsets, gridOffset: gridOffset)
            let backward = reciprocal(1, direction: 1, offsets: offsets, gridOffset: gridOffset).map { ($0.1, $0.0) }
            for pair in forward + backward where combined.allSatisfy({ notNear(pair.0, $0.0) && notNear(pair.1, $0.1) }) {
                combined.append(pair)
            }
            if combined.count >= 30 { break }
        }
        return combined
    }

    static func metrics(_ matches: [(Point, Point)], width: Int, height: Int) -> Metrics {
        guard !matches.isEmpty else {
            return Metrics(matches: 0, medianVertical: 0, p90Vertical: 0, horizontalCoverage: 0,
                           verticalCoverage: 0, correctlyOrderedFraction: 0)
        }
        let vertical = matches.map { abs($0.0.y - $0.1.y) }.sorted()
        let ordered = matches.filter { $0.0.x - $0.1.x >= -1 }.count
        let xs = matches.map { $0.0.x }
        let ys = matches.map { $0.0.y }
        return Metrics(matches: matches.count, medianVertical: vertical[vertical.count / 2],
                       p90Vertical: vertical[Int(ceil(0.9 * Double(vertical.count - 1)))],
                       horizontalCoverage: Double(xs.max()! - xs.min()!) / Double(width),
                       verticalCoverage: Double(ys.max()! - ys.min()!) / Double(height),
                       correctlyOrderedFraction: Double(ordered) / Double(matches.count))
    }

    private static func blur(_ pixels: [UInt8], width: Int, height: Int) -> [UInt8] {
        var smoothed = pixels
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let horizontal = Int(pixels[i - 1]) + Int(pixels[i + 1])
                let vertical = Int(pixels[i - width]) + Int(pixels[i + width])
                let diagonals = Int(pixels[i - width - 1]) + Int(pixels[i - width + 1])
                    + Int(pixels[i + width - 1]) + Int(pixels[i + width + 1])
                smoothed[i] = UInt8((4 * Int(pixels[i]) + 2 * (horizontal + vertical) + diagonals) / 16)
            }
        }
        return smoothed
    }

    private static func corners(_ pixels: [UInt8], width: Int, height: Int, radius: Int, tileSize: Int,
                                spacing: Int, gridOffset: Int) -> [Point] {
        var points: [(strength: Double, point: Point)] = []
        for top in stride(from: radius + gridOffset, to: height - radius, by: tileSize) {
            for left in stride(from: radius + gridOffset, to: width - radius, by: tileSize) {
                var best: (Double, Point) = (40, Point.zero)
                for y in stride(from: top, to: min(top + tileSize, height - radius), by: 3) {
                    for x in stride(from: left, to: min(left + tileSize, width - radius), by: 3) {
                        let center = y * width + x
                        var xx = 0, yy = 0, xy = 0
                        for row in [-2, 0, 2] {
                            for col in [-2, 0, 2] {
                                let i = center + row * width + col
                                let dx = Int(pixels[i + 1]) - Int(pixels[i - 1])
                                let dy = Int(pixels[i + width]) - Int(pixels[i - width])
                                xx += dx * dx
                                yy += dy * dy
                                xy += dx * dy
                            }
                        }
                        let strength = Double(xx + yy) - hypot(Double(xx - yy), Double(2 * xy))
                        if strength > best.0 { best = (strength, Point(x, y)) }
                    }
                }
                if best.0 > 40 { points.append(best) }
            }
        }
        let ranked = points.sorted { $0.strength > $1.strength }
        guard spacing > 0 else { return ranked.prefix(240).map(\.point) }
        var picked: [Point] = []
        for candidate in ranked where picked.allSatisfy({
            let dx = $0.x - candidate.point.x
            let dy = $0.y - candidate.point.y
            return dx * dx + dy * dy >= spacing * spacing
        }) {
            picked.append(candidate.point)
            if picked.count == 240 { break }
        }
        return picked
    }

    private static func match(_ source: UnsafeBufferPointer<UInt8>, to target: UnsafeBufferPointer<UInt8>,
                              at point: Point, width: Int, height: Int,
                              offsets: [Int], radius: Int, horizontal: Int, direction: Int) -> Point? {
        let samples = offsets.map { Int(source[point.y * width + point.x + $0]) }
        let n = samples.count
        let sum = samples.reduce(0, +)
        let centered = samples.map { n * $0 - sum }
        let energy = zip(samples, centered).reduce(0) { $0 + $1.0 * $1.1 }
        guard energy >= n * n * 16 else { return nil }
        let firstX = max(radius, point.x - (direction > 0 ? 2 : horizontal))
        let lastX = min(width - radius - 1, point.x + (direction < 0 ? 2 : horizontal))
        let firstY = max(radius, point.y - 12), lastY = min(height - radius - 1, point.y + 12)
        let rowLength = lastX - firstX + 1
        var scores = [Float](repeating: -1, count: rowLength * (lastY - firstY + 1))
        var best = -Float.infinity
        var winner = Point.zero
        for y in firstY...lastY {
            for x in firstX...lastX {
                let center = y * width + x
                var dot = 0, targetSum = 0, squares = 0
                for i in offsets.indices {
                    let v = Int(target[center + offsets[i]])
                    dot += centered[i] * v
                    targetSum += v
                    squares += v * v
                }
                let variance = n * squares - targetSum * targetSum
                guard dot > 0, variance >= n * n * 16 else { continue }
                let score = Float(dot) / sqrt(Float(energy) * Float(variance))
                scores[(y - firstY) * rowLength + x - firstX] = score
                if score > best { best = score; winner = Point(x, y) }
            }
        }
        guard best >= 0.82 else { return nil }
        for y in firstY...lastY {
            for x in firstX...lastX where abs(x - winner.x) > 2 || abs(y - winner.y) > 2 {
                if best - scores[(y - firstY) * rowLength + x - firstX] < 0.065 { return nil }
            }
        }
        return winner
    }
}
