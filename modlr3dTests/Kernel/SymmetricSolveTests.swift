//
//  SymmetricSolveTests.swift
//  modlr3dTests
//

import XCTest
import simd
@testable import modlr3d

final class SymmetricSolveTests: XCTestCase {

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func nextDouble() -> Double {
            Double(next() >> 11) / Double(1 << 53)
        }
        mutating func randomUnitVector() -> SIMD3<Double> {
            while true {
                let x = nextDouble() * 2 - 1
                let y = nextDouble() * 2 - 1
                let z = nextDouble() * 2 - 1
                let v = SIMD3(x, y, z)
                let len = simd_length(v)
                if len > 0.1 && len <= 1.0 {
                    return v / len
                }
            }
        }
    }

    private func normalMatrix(_ normals: [SIMD3<Double>], eps: Double = 1e-9) -> simd_double3x3 {
        var a = simd_double3x3(diagonal: SIMD3(repeating: eps))
        for n in normals {
            a += simd_double3x3(columns: (n * n.x, n * n.y, n * n.z))
        }
        return a
    }

    func testSingleRandomUnitNormal() {
        var rng = SplitMix64(state: 0x123456789ABCDEF0)
        for i in 0..<300 {
            let n = rng.randomUnitVector()
            let a = normalMatrix([n])
            let b = -n
            let x = SymmetricSolve.solve(a, b)
            XCTAssertLessThan(simd_distance(x, -n), 1e-5, "sample \(i): n=\(n), x=\(x)")
        }
    }

    func testTwoIndependentNormals() {
        var rng = SplitMix64(state: 0xCAFEBABEDEADBEEF)
        var tested = 0
        while tested < 50 {
            let n1 = rng.randomUnitVector()
            let n2 = rng.randomUnitVector()
            let cross = simd_cross(n1, n2)
            guard simd_length(cross) > 0.2 else { continue }
            let t1 = -1.0
            let t2 = tested.isMultiple(of: 2) ? -1.0 : 0.0
            let a = normalMatrix([n1, n2])
            let b = n1 * t1 + n2 * t2
            let x = SymmetricSolve.solve(a, b)
            XCTAssertEqual(simd_dot(n1, x), t1, accuracy: 1e-5, "pair \(tested)")
            XCTAssertEqual(simd_dot(n2, x), t2, accuracy: 1e-5, "pair \(tested)")
            XCTAssertEqual(simd_dot(simd_normalize(cross), x), 0.0, accuracy: 1e-5, "pair \(tested)")
            tested += 1
        }
    }

    func testThreeIndependentNormals() {
        var rng = SplitMix64(state: 0x0FEDCBA987654321)
        var tested = 0
        while tested < 50 {
            let n1 = rng.randomUnitVector()
            let n2 = rng.randomUnitVector()
            let n3 = rng.randomUnitVector()
            let det = simd_dot(n1, simd_cross(n2, n3))
            guard abs(det) > 0.2 else { continue }
            let t1 = -1.0
            let t2 = tested % 3 == 0 ? 0.0 : -1.0
            let t3 = -1.0
            let a = normalMatrix([n1, n2, n3])
            let b = n1 * t1 + n2 * t2 + n3 * t3
            let x = SymmetricSolve.solve(a, b)
            XCTAssertEqual(simd_dot(n1, x), t1, accuracy: 1e-5, "triple \(tested)")
            XCTAssertEqual(simd_dot(n2, x), t2, accuracy: 1e-5, "triple \(tested)")
            XCTAssertEqual(simd_dot(n3, x), t3, accuracy: 1e-5, "triple \(tested)")
            tested += 1
        }
    }
}
