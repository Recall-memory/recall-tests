import Foundation

let day = 86_400.0

struct RNG: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }
    mutating func some(_ r: ClosedRange<Double>) -> Double { Double.random(in: r, using: &self) }
    mutating func some(_ r: ClosedRange<Int>) -> Int { Int.random(in: r, using: &self) }
}

setlinebuf(stdout)
let args = CommandLine.arguments
let answer = await minutes(URL(fileURLWithPath: args[1]), seed: Int(args[2])!, days: Int(args[3])!, slip: args.count > 4 ? Int(args[4])! : 0)
print(answer.line)
exit(answer.code)
