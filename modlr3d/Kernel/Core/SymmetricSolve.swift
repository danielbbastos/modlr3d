import simd

/// Solves a x = b for a symmetric positive-definite 3x3 matrix by LDL^T.
/// Use this, never `a.inverse * b`, for `eps I + sum(n nT)`: with one
/// normal its determinant is below rounding error and the inverse is noise.
nonisolated enum SymmetricSolve {
    static func solve(_ a: simd_double3x3, _ b: SIMD3<Double>) -> SIMD3<Double> {
        let d0 = a[0][0]
        let l10 = a[0][1] / d0, l20 = a[0][2] / d0
        let d1 = a[1][1] - l10 * a[0][1]
        let l21 = (a[1][2] - l20 * a[0][1]) / d1
        let d2 = a[2][2] - l20 * a[0][2] - l21 * l21 * d1
        let y1 = b.y - l10 * b.x
        let y2 = b.z - l20 * b.x - l21 * y1
        let z = y2 / d2
        let y = y1 / d1 - l21 * z
        return SIMD3(b.x / d0 - l10 * y - l20 * z, y, z)
    }
}
