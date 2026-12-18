@testable import PeekCore
import XCTest

final class BigUIntTests: XCTestCase {
    func testSmallModPow() throws {
        XCTAssertEqual(try BigUInt.modPow(BigUInt(4), BigUInt(13), BigUInt(497)), BigUInt(limbs: [445]))
        XCTAssertEqual(try BigUInt.modPow(BigUInt(7), BigUInt(0), BigUInt(13)).trimmed, [1])
    }

    func testMatchesRandomSmallReference() throws {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let m = UInt64.random(in: 3...UInt64(UInt32.max), using: &rng) | 1
            let b = UInt64.random(in: 0..<m, using: &rng)
            let e = UInt64.random(in: 0...1000, using: &rng)
            var expected: UInt64 = 1 % m
            for _ in 0..<e { expected = expected * b % m }
            XCTAssertEqual(try BigUInt.modPow(BigUInt(b), BigUInt(e), BigUInt(m)).trimmed, [expected], "\(b)^\(e) mod \(m)")
        }
    }

    func test1024BitVectorFromPython() throws {
        // python3: random.seed(7); p=(1<<1023)+getrandbits(1022)|1; b=getrandbits(1000); e=getrandbits(1024); pow(b,e,p)
        let p = BigUInt(bigEndian: bytes("a85c2cce39263059f28c105d1fb17c2390c192cfd3ac94af0f21ddb66cad4a268d116ece1738f7d93d9c172411e20b8f6b0d549b6f03675a1600a35a099950d836f675cc81e74ef5e8e25d940ed904759531985d5d9dc9f81818e811892f902bd23f0824128b2f330c5c7fd0a6a3a4506513270e269e0d37f2a74de452e6b439"))
        let b = BigUInt(bigEndian: bytes("185f557203301850c5a38fd547923a736994e3bf911a61dbe22e44158bae97ba94d0eda82f8f6d05584ef8aa38922766581e27a1c08a6a63ec24ede6a46b4cb2424a23d5962217beaddbc496cb8e81973e0becd7b03898d190f9ebdacc0cb1e29c658cda1495e60af593bd04cf0fd630f1f29d0da9953f48f1a09f76b5"))
        let e = BigUInt(bigEndian: bytes("57ee05cde00902c77ebff206867347214cdd2055930d6eaf14f4733f3e7d1bfbc7a2ea20b2f14c942e05319acb5c74273f98e2774cbd87ad5c90a9587403e430ec66a78795e761d17731af10506bf2efc6f877186d76b07e881ed162ae2eb1547f15052434b9b5df9e7769b10f4205b4907a70c31012f037b64ce4228c38fb29"))
        let expected = "60086f78120210d1d553309d3288a518c4b9dffb34cd1e555a2f9d7f95927f022dd79b8c86cc9e46ffbbf53d1ee52f6cd7e2cf542862290699d570621d43d1621d5af5c5137a8bba8a10cd379429c9d802a0d4d3f869ba19addf24e3585cb04eac75096d9b5f4e8c0d8d100345545a04b0196b269666525794d32a2d98e8d01c"
        XCTAssertEqual(hex(try BigUInt.modPow(b, e, p).bigEndianBytes(count: 128)), expected)
    }

    func testEvenModulusRejected() {
        XCTAssertThrowsError(try BigUInt.modPow(BigUInt(3), BigUInt(5), BigUInt(10)))
    }
}
