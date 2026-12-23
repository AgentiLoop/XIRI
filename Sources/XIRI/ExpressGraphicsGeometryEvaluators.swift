// ExpressGraphicsGeometryEvaluators.swift
// Curves and surfaces the GR2 board evaluates itself: the graphics library
// cuts a NURBS curve or surface into Bezier pieces, sends their control
// points and then only parameter values, and the geometry engine works out
// colours, normals and positions.
// The references do not list these commands. Words, map numbers and formulas
// were read from IRIX 5.3's libgl.so: its xp_GE_ routines send the commands,
// its gl_GE_ routines do the same work on the main processor. There,
// nurbscurve uses the board and nurbssurface always the main processor, so
// the surface commands have been seen in the library only. Not compared with
// a real board.
//
//   087 0                 a new curve or surface: all maps off
//   088 7 words           map type, u order, u offset, u scale, v order (0
//                         for a curve), v offset, v scale; the parameter of
//                         the piece is offset + scale * parameter
//   089...08c             a control point: its number, two to five values;
//                         v runs fastest
//   08d 0                 the map is complete
//   09a, 09b t, 09c       a curve as a line strip through parameters t
//   08e v, 08f, 08e v     the two v of a strip, 090; 091 u and 092 u its
//                         places; 093 ends it
//   094...099             a triangle mesh of single points: 095, 096 and 097
//                         u, v; 098 swaps, 099 ends
//   09d 0                 the curve or surface is complete
//
// Map type: bit 0 rational, bits 5...2 values a point, bits 9...6 the map: 1
// position, 2 texture coordinate (no use here), 3 colour.
// Model choice: rational values are divided in curves too, where the
// library's own routine forgets to divide a colour.

extension ExpressGraphicsGeometryCommandInterpreter {
    struct EvaluatorMap: Codable {
        var isRational = false, valueCount = 0
        var orderU = 0, orderV = 1, isSurface = false
        var offsetU: Float = 0, scaleU: Float = 1, offsetV: Float = 0, scaleV: Float = 1
        var points = [Float]()

        /// de Casteljau over `order` points `stride` apart: the point and,
        /// but for a constant factor, the derivative.
        static func bezier(_ values: [Float], first: Int, stride: Int, order: Int, at t: Float) -> (value: Float, slope: Float) {
            var row = (0..<order).map { values[first + $0 * stride] }
            guard order > 1 else { return (row[0], 0) }
            for count in Swift.stride(from: order - 1, to: 1, by: -1) {
                for index in 0..<count { row[index] = row[index + 1] * t + row[index] * (1 - t) }
            }
            return (row[1] * t + row[0] * (1 - t), row[1] - row[0])
        }

        func evaluate(u: Float, v: Float) -> (value: [Float], slopeU: [Float], slopeV: [Float]) {
            let s = scaleU * u + offsetU, t = scaleV * v + offsetV
            var value = [Float](), slopeU = [Float](), slopeV = [Float]()
            for component in 0..<valueCount {
                let rows = (0..<orderU).map {
                    Self.bezier(points, first: $0 * orderV * valueCount + component, stride: valueCount, order: orderV, at: t)
                }
                let along = Self.bezier(rows.map { $0.value }, first: 0, stride: 1, order: orderU, at: s)
                value.append(along.value); slopeU.append(along.slope)
                slopeV.append(Self.bezier(rows.map { $0.slope }, first: 0, stride: 1, order: orderU, at: s).value)
            }
            return (value, slopeU, slopeV)
        }
    }

    struct Evaluators: Codable {
        var maps = [Int: EvaluatorMap]()
        var mapBeingSent: Int?
        /// The v of a strip's two edges. 08e sets the second; 08f exchanges
        /// them, so that the next strip can keep an edge.
        var edges = StripEdges()
        struct StripEdges: Codable { var first: Float = 0, second: Float = 0 }
    }

    /// False for a map no board can hold.
    mutating func setEvaluatorMap(words: [ReceivedWord]) -> Bool {
        let type = words[0].integer, orderU = words[1].integer, orderV = words[4].integer
        var map = EvaluatorMap()
        (map.isRational, map.valueCount) = (type & 1 != 0, (type >> 2) & 15)
        (map.orderU, map.orderV, map.isSurface) = (orderU, max(orderV, 1), orderV > 0)
        (map.offsetU, map.scaleU) = (words[2].number, words[3].number)
        (map.offsetV, map.scaleV) = (words[5].number, words[6].number)
        context.evaluators.mapBeingSent = nil
        guard (1...100).contains(orderU), (0...100).contains(orderV), (1...5).contains(map.valueCount) else { return false }
        map.points = [Float](repeating: 0, count: orderU * map.orderV * map.valueCount)
        context.evaluators.mapBeingSent = (type >> 6) & 15
        context.evaluators.maps[(type >> 6) & 15] = map
        return true
    }

    mutating func setEvaluatorPoint(words: [ReceivedWord]) {
        guard let number = context.evaluators.mapBeingSent, let count = context.evaluators.maps[number]?.valueCount,
              words.count == count + 1, words[0].integer >= 0,
              (words[0].integer + 1) * count <= context.evaluators.maps[number]!.points.count else { return }
        for index in 0..<count { context.evaluators.maps[number]!.points[words[0].integer * count + index] = words[index + 1].number }
    }

    /// Colour, normal and position at a parameter, as the program would
    /// have sent them.
    mutating func drawEvaluatedPoint(u: Float, v: Float, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        if let map = context.evaluators.maps[3], map.valueCount >= 3 {
            var color = map.evaluate(u: u, v: v).value
            if map.isRational, let weight = color.popLast(), weight != 0 { color = color.map { $0 / weight } }
            if color.count >= 3 {
                setCurrentColor(SIMD4(color[0], color[1], color[2], color.count > 3 ? color[3] : 1), overridesLighting: true)
            }
        }
        guard let map = context.evaluators.maps[1], map.valueCount >= 2 else { return }
        let (value, slopeU, slopeV) = map.evaluate(u: u, v: v)
        let coordinateCount = min(3, map.isRational ? map.valueCount - 1 : map.valueCount)
        func coordinates(_ values: [Float]) -> SIMD3<Float> {
            SIMD3(values[0], values[1], coordinateCount > 2 ? values[2] : 0)
        }
        guard coordinateCount >= 2 else { return }
        let position = coordinates(value), weight = map.isRational ? value[map.valueCount - 1] : 1
        if map.isSurface {
            // The slopes of position / weight, but for a factor.
            var a = coordinates(slopeU), b = coordinates(slopeV)
            if map.isRational {
                a = a * weight - position * slopeU[map.valueCount - 1]
                b = b * weight - position * slopeV[map.valueCount - 1]
            }
            context.normal = Self.unit(SIMD3(a.y * b.z - b.y * a.z, a.z * b.x - b.z * a.x, a.x * b.y - b.x * a.y))
            context.irisColorOverridesLighting = false
        }
        receiveVertex(transform(position.x, position.y, position.z, weight), frameBuffer: &frameBuffer)
    }

    mutating func drawEvaluatedEdgePair(u: Float, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let edges = context.evaluators.edges
        drawEvaluatedPoint(u: u, v: edges.first, frameBuffer: &frameBuffer)
        drawEvaluatedPoint(u: u, v: edges.second, frameBuffer: &frameBuffer)
    }
}
