import Foundation
import simd

public struct RoomScript: Decodable {
    public let rate: Int
    public let start: Int
    let frames: Int
    public let voiceFrames: Int
    let moveFrames: Int
    let positions: [[Float]]
    let contact: [Int]?
    public let cupEar: Bool

    private enum CodingKeys: String, CodingKey {
        case rate, start, frames, voiceFrames, moveFrames, positions, contact, cupEar
        case cupEarSnake = "cup_ear"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rate = try c.decode(Int.self, forKey: .rate)
        start = try c.decode(Int.self, forKey: .start)
        frames = try c.decode(Int.self, forKey: .frames)
        voiceFrames = try c.decode(Int.self, forKey: .voiceFrames)
        moveFrames = try c.decode(Int.self, forKey: .moveFrames)
        positions = try c.decode([[Float]].self, forKey: .positions)
        contact = try c.decodeIfPresent([Int].self, forKey: .contact)
        cupEar = try c.decodeIfPresent(Bool.self, forKey: .cupEarSnake)
            ?? c.decodeIfPresent(Bool.self, forKey: .cupEar) ?? false
    }

    static func world(_ position: [Float]) -> SIMD3<Float> {
        position.count == 3 ? SIMD3(position[0], position[2], -position[1]) : SIMD3(0.4, 0, -0.4)
    }

    public func position(_ sample: Int, head: simd_quatf) -> SIMD3<Float> {
        guard let first = positions.first else { return Self.world([]) }
        let at = min(Float(positions.count - 1), Float(max(0, sample)) * Float(positions.count - 1) / Float(max(moveFrames, 1)))
        let i = Int(at), u = at - Float(i)
        let a = Self.world(positions[i])
        let b = positions.count == 1 ? Self.world(first) : Self.world(positions[min(i + 1, positions.count - 1)])
        let room = a + (b - a) * u
        guard let contact, contact.count == 2 else { return room }
        let ramp = Float(rate) * 0.08
        let follow = max(0, min(1, Float(sample - contact[0]) / ramp, Float(contact[1] - sample) / ramp))
        return room + (head.act(room) - room) * follow
    }

    public func palmGain(at sample: Int) -> Float {
        guard cupEar, sample >= 0, sample < frames else { return 0 }
        let p = position(sample, head: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
        let distance = simd_length(SIMD3(abs(p.x) - 0.0875, p.y, p.z))
        return max(0, min(1, (0.30 - distance) / 0.16))
    }
}
