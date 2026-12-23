// ExpressGraphicsGeometryLighting.swift
// Vertex colours of the GR2 geometry commands: lights and materials, fog and
// depth cueing. Parameter numbers, vectors and tables as described in
// techomancer/gr2 HQ2.h ("Lighting", "Fog"; BSD-3-Clause, facts only). Fog and
// depth cue constants read from IRIX 5.3's libGLcore and libgl. The GE7
// microcode is not decoded; the equations are those of the OpenGL 1.0
// specification with the libraries' lookup tables.

import Foundation

extension ExpressGraphicsGeometryCommandInterpreter {
    struct Light: Codable {
        var ambient = SIMD3<Float>(repeating: 0)
        var diffuse = SIMD3<Float>(repeating: 0)
        var specular = SIMD3<Float>(repeating: 0)
        /// Eye space; w 0 is a direction towards the light.
        var position = SIMD4<Float>(0, 0, 1, 0)
        var spotDirection = SIMD3<Float>(0, 0, -1)
        /// Linear, quadratic, constant.
        var attenuation = SIMD3<Float>(0, 0, 1)
        var isSpot = false
        var spotScale: Float = 1, spotStart: Float = 0
        var next = -1
    }

    static func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { a.x * b.x + a.y * b.y + a.z * b.z }
    static func unit(_ a: SIMD3<Float>) -> SIMD3<Float> {
        let length = dot(a, a).squareRoot()
        return length > 0 ? a / length : SIMD3(repeating: 0)
    }

    private var isLightingEnabled: Bool {
        ((context.keptStateWords[0x0db] ?? context.keptStateWords[0x10e])?.last ?? 0) != 0 && !context.irisColorOverridesLighting
    }
    private var isTwoSided: Bool { (context.keptStateWords[0x0d4]?.last ?? 0) != 0 }

    /// Front and back colours of a vertex at an eye position; a colour index
    /// is carried in red.
    func vertexColors(eye: SIMD4<Float>) -> (front: SIMD4<Float>, back: SIMD4<Float>) {
        let current = context.isColorIndexVisual ? SIMD4(context.colorIndex, 0, 0, 1)
            : SIMD4(context.red, context.green, context.blue, context.alpha)
        var front = current, back = current
        if isLightingEnabled, !context.isColorIndexVisual || (context.lightModel[2] ?? 0) != 0 {
            front = litColor(eye: eye, isBackFace: false)
            back = isTwoSided ? litColor(eye: eye, isBackFace: true) : front
        }
        return (fogged(front, eye: eye), fogged(back, eye: eye))
    }

    private func litColor(eye: SIMD4<Float>, isBackFace: Bool) -> SIMD4<Float> {
        let face: UInt32 = isBackFace ? 1 : 0
        func vector(_ token: UInt32, _ fallback: Float = 0) -> SIMD3<Float> {
            guard let words = context.keptStateWords[token], words.count >= 3 else { return SIMD3(repeating: fallback) }
            return SIMD3(Float(bitPattern: words[0]), Float(bitPattern: words[1]), Float(bitPattern: words[2]))
        }
        let n = context.normal
        let matrix = context.keptStateWords[0x039]?.map { Float(bitPattern: $0) } ?? [1, 0, 0, 0, 1, 0, 0, 0, 1]
        var normal = SIMD3(n.x * matrix[0] + n.y * matrix[3] + n.z * matrix[6],
                           n.x * matrix[1] + n.y * matrix[4] + n.z * matrix[7],
                           n.x * matrix[2] + n.y * matrix[5] + n.z * matrix[8])
        if (context.keptStateWords[0x082]?.first ?? 0) != 0 { normal = Self.unit(normal) }
        if isBackFace { normal = -normal }
        let hasLocalViewer = (context.lightModel[6] ?? 0) != 0
        // 0x075 already holds the lights' ambient unless the path is local
        // or two-sided.
        let addsLightAmbient = (context.lightModel[3] ?? 0) != 0 || hasLocalViewer || isTwoSided
        let ambient = vector(0x078 + face, 0.2), diffuse = vector(0x07a + face, 0.8), specular = vector(0x07c + face)
        let table = context.lightingTables[Int(face)] ?? []
        let tableScale = context.lightParameters[isBackFace ? 24 : 2] ?? 1
        let tableStart = context.lightParameters[isBackFace ? 25 : 3] ?? 0
        let position = eye.w != 0 ? SIMD3(eye.x, eye.y, eye.z) / eye.w : SIMD3(eye.x, eye.y, eye.z)
        let viewer = hasLocalViewer ? Self.unit(-position) : SIMD3<Float>(0, 0, 1)
        var color = vector(0x076 + face) + ambient * vector(0x075)
        var diffuseLevel: Float = 0, specularLevel: Float = 0
        var slot = Int(context.lightParameters[4] ?? -1)
        for _ in 0..<min(8, max(0, Int(context.lightParameters[10] ?? 0))) {
            guard (0..<8).contains(slot) else { break }
            let light = context.lights[slot], selected = slot
            slot = light.next
            var direction = SIMD3(light.position.x, light.position.y, light.position.z), strength: Float = 1
            if light.position.w != 0 {
                direction -= position
                let distance = Self.dot(direction, direction).squareRoot()
                let divisor = light.attenuation.z + light.attenuation.x * distance + light.attenuation.y * distance * distance
                if divisor > 0 { strength = 1 / divisor }
            }
            direction = Self.unit(direction)
            if light.isSpot, light.position.w != 0, let spotTable = context.lightingTables[2 + selected], !spotTable.isEmpty {
                let cosine = Self.dot(-direction, Self.unit(light.spotDirection))
                let place = (cosine - light.spotStart) * light.spotScale
                strength *= place < 0 ? 0 : spotTable[Int(min(Float(spotTable.count - 1), place))]
            }
            var added = addsLightAmbient ? ambient * light.ambient : SIMD3<Float>(repeating: 0)
            let lambert = max(0, Self.dot(normal, direction))
            added += diffuse * light.diffuse * lambert
            diffuseLevel += light.diffuse.x * lambert * strength
            if lambert > 0, table.count == 128 {
                let cosine = max(0, Self.dot(normal, Self.unit(direction + viewer)))
                let place = (cosine - tableStart) * tableScale
                let highlight = place < 0 ? 0 : table[Int(min(127, place))]
                added += specular * light.specular * highlight
                specularLevel += light.specular.x * highlight * strength
            }
            color += added * strength
        }
        if context.isColorIndexVisual {
            // Ambient index, then the ways to the diffuse and specular ones.
            let first = isBackFace ? 21 : 18
            let ambientIndex = context.lightParameters[first] ?? 0
            let highlight = min(1, specularLevel)
            let index = ambientIndex + (context.lightParameters[first + 1] ?? 0) * min(1, diffuseLevel) * (1 - highlight)
                + (context.lightParameters[first + 2] ?? 0) * highlight
            return SIMD4(index, 0, 0, 1)
        }
        let words = context.keptStateWords[0x07a + face]
        let alpha = words.map { $0.count >= 4 ? Float(bitPattern: $0[3]) : 1 } ?? 1
        func limited(_ value: Float) -> Float { min(1, max(0, value)) }
        return SIMD4(limited(color.x), limited(color.y), limited(color.z), limited(alpha))
    }

    private static func powerOf255(_ exponent: Float) -> Float { Foundation.exp(exponent * 5.541_263_5) }

    /// 0x027 on or off; 0x028 mode, a, b, red, green, blue. Mode 0 is linear:
    /// (a - distance) * b. Modes 1 and 2 are exponential in powers of 255,
    /// as both libraries scale the density by 1 / ln 255 or its root.
    private func fogged(_ color: SIMD4<Float>, eye: SIMD4<Float>) -> SIMD4<Float> {
        guard !context.isColorIndexVisual, (context.keptStateWords[0x027]?.first ?? 0) != 0,
              let words = context.keptStateWords[0x028], words.count == 6 else { return color }
        let distance = abs(eye.w != 0 ? eye.z / eye.w : eye.z)
        let a = Float(bitPattern: words[1]), b = Float(bitPattern: words[2])
        let clear: Float
        switch words[0] {
        case 0: clear = (a - distance) * b
        case 1: clear = Self.powerOf255(-a * distance)
        default: clear = Self.powerOf255(-(a * distance) * (a * distance))
        }
        let share = clear.isNaN ? 1 : min(1, max(0, clear))
        func mixed(_ value: Float, _ word: UInt32) -> Float { value * share + Float(bitPattern: word) * (1 - share) }
        return SIMD4(mixed(color.x, words[3]), mixed(color.y, words[4]), mixed(color.z, words[5]), color.w)
    }

    /// Depth cueing (0x015): the colour follows window z between the two
    /// ends of 0x034 (colour index) or 0x033 (red, green, blue).
    func depthCuedColor(_ color: SIMD4<Float>, windowZ: Float) -> SIMD4<Float> {
        guard (context.keptStateWords[0x015]?.first ?? 0) != 0 else { return color }
        func signed(_ word: UInt32) -> Float { Float(Int32(bitPattern: word)) }
        guard let words = context.keptStateWords[context.isColorIndexVisual ? 0x034 : 0x033], words.count >= 4 else { return color }
        let near = signed(words[0]), far = signed(words[1])
        guard near != far else { return color }
        let share = min(1, max(0, (windowZ - far) / (near - far)))
        func between(_ index: Int) -> Float { signed(words[index]) + (signed(words[index + 1]) - signed(words[index])) * share }
        if context.isColorIndexVisual { return SIMD4(between(2), 0, 0, 1) }
        guard words.count == 8 else { return color }
        return SIMD4(between(2) / 255, between(4) / 255, between(6) / 255, color.w)
    }
}
