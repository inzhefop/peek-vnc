/// Minimal fixed-width unsigned big integer, just enough for Diffie-Hellman in ARD auth.
/// Limbs are little-endian `UInt64`s.
struct BigUInt: Equatable {
    var limbs: [UInt64]

    init(_ value: UInt64) {
        limbs = [value]
    }

    init(limbs: [UInt64]) {
        self.limbs = limbs.isEmpty ? [0] : limbs
    }

    init(bigEndian bytes: [UInt8]) {
        var l = [UInt64](repeating: 0, count: max(1, (bytes.count + 7) / 8))
        for (i, b) in bytes.reversed().enumerated() {
            l[i / 8] |= UInt64(b) << UInt64((i % 8) * 8)
        }
        limbs = l
    }

    func bigEndianBytes(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let limb = i / 8
            guard limb < limbs.count else { break }
            out[count - 1 - i] = UInt8(truncatingIfNeeded: limbs[limb] >> UInt64((i % 8) * 8))
        }
        return out
    }

    /// Limbs with high zero limbs removed (at least one limb).
    var trimmed: [UInt64] {
        var l = limbs
        while l.count > 1, l.last == 0 { l.removeLast() }
        return l
    }

    var bitWidth: Int {
        let t = trimmed
        guard let top = t.last, top != 0 else { return 0 }
        return (t.count - 1) * 64 + (64 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 64
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> UInt64(i % 64)) & 1 == 1
    }

    enum Failure: Error { case evenModulus, operandTooLarge }

    /// `base^exponent mod modulus` via Montgomery multiplication. `modulus` must be odd.
    static func modPow(_ base: BigUInt, _ exponent: BigUInt, _ modulus: BigUInt) throws -> BigUInt {
        let m = modulus.trimmed
        let n = m.count
        guard m[0] & 1 == 1 else { throw Failure.evenModulus }
        if n == 1 && m[0] == 1 { return BigUInt(0) }

        var b = base.trimmed
        guard b.count <= n else { throw Failure.operandTooLarge }
        b += [UInt64](repeating: 0, count: n - b.count)
        while compare(b, m) >= 0 { subtract(&b, m) }

        // -m^-1 mod 2^64 via Newton iteration.
        var inv: UInt64 = m[0]
        for _ in 0..<6 { inv = inv &* (2 &- m[0] &* inv) }
        let mInv = 0 &- inv

        // R^2 mod m, where R = 2^(64n): start at 1 and double 2*64*n times.
        var r2 = [UInt64](repeating: 0, count: n)
        r2[0] = 1
        for _ in 0..<(128 * n) {
            var carry: UInt64 = 0
            for i in 0..<n {
                let v = r2[i]
                r2[i] = (v << 1) | carry
                carry = v >> 63
            }
            if carry != 0 || compare(r2, m) >= 0 { subtract(&r2, m) }
        }

        var one = [UInt64](repeating: 0, count: n)
        one[0] = 1
        let baseM = montMul(b, r2, m, mInv)
        var acc = montMul(one, r2, m, mInv) // R mod m == 1 in Montgomery form
        let bits = exponent.bitWidth
        if bits > 0 {
            for i in stride(from: bits - 1, through: 0, by: -1) {
                acc = montMul(acc, acc, m, mInv)
                if exponent.bit(i) { acc = montMul(acc, baseM, m, mInv) }
            }
        }
        return BigUInt(limbs: montMul(acc, one, m, mInv))
    }

    // MARK: Limb helpers

    @inline(__always)
    private static func mulAdd(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> (hi: UInt64, lo: UInt64) {
        // a*b + c + d never overflows 128 bits.
        let (h, l) = a.multipliedFullWidth(by: b)
        let (l1, o1) = l.addingReportingOverflow(c)
        let (l2, o2) = l1.addingReportingOverflow(d)
        return (h &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0), l2)
    }

    static func compare(_ a: [UInt64], _ b: [UInt64]) -> Int {
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
        }
        return 0
    }

    static func subtract(_ a: inout [UInt64], _ b: [UInt64]) {
        var borrow: UInt64 = 0
        for i in 0..<a.count {
            let (d1, o1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            a[i] = d2
            borrow = (o1 || o2) ? 1 : 0
        }
    }

    /// CIOS Montgomery product: a * b * R^-1 mod m.
    static func montMul(_ a: [UInt64], _ b: [UInt64], _ m: [UInt64], _ mInv: UInt64) -> [UInt64] {
        let n = m.count
        var t = [UInt64](repeating: 0, count: n + 2)
        for i in 0..<n {
            var c: UInt64 = 0
            let bi = b[i]
            for j in 0..<n {
                (c, t[j]) = mulAdd(a[j], bi, t[j], c)
            }
            var (s, o) = t[n].addingReportingOverflow(c)
            t[n] = s
            t[n + 1] = o ? 1 : 0

            let u = t[0] &* mInv
            (c, _) = mulAdd(u, m[0], t[0], 0)
            for j in 1..<n {
                (c, t[j - 1]) = mulAdd(u, m[j], t[j], c)
            }
            (s, o) = t[n].addingReportingOverflow(c)
            t[n - 1] = s
            t[n] = t[n + 1] &+ (o ? 1 : 0)
        }
        var r = Array(t[0..<n])
        if t[n] != 0 || compare(r, m) >= 0 { subtract(&r, m) }
        return r
    }
}
