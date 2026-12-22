import Foundation
import Testing
@testable import PlugMirror

/// The tap a recording uses to share the mirroring session's video.
@Suite struct VideoTapTests {
    final class Owner {
        var sizes: [String] = []
        var packets = 0
        var ends: [String] = []

        func handlers() -> VideoTap.Handlers {
            .init(onSize: { self.sizes.append("\($0)x\($1)") },
                  onPacket: { _ in self.packets += 1 },
                  onEnd: { self.ends.append($0) })
        }
    }

    let packet = MediaPacket(data: Data([0, 0, 1, 0x65]), pts: 0, isConfig: false, isKeyFrame: true)

    @Test func forwardsOnlyWhileAttached() {
        let tap = VideoTap(), owner = Owner()
        tap.packet(packet)
        tap.attach(owner, owner.handlers())
        tap.size(1080, 2400)
        tap.packet(packet)
        tap.detach(owner)
        tap.packet(packet)
        #expect(owner.sizes == ["1080x2400"])
        #expect(owner.packets == 1)
    }

    @Test func aLateDetachLeavesTheNextOwnerAttached() {
        let tap = VideoTap(), first = Owner(), second = Owner()
        tap.attach(first, first.handlers())
        tap.attach(second, second.handlers())
        tap.detach(first)
        tap.packet(packet)
        #expect(first.packets == 0)
        #expect(second.packets == 1)
    }

    @Test func endTellsTheOwnerOnceAndDetachesIt() {
        let tap = VideoTap(), owner = Owner()
        tap.attach(owner, owner.handlers())
        tap.end("gone")
        tap.end("again")
        tap.packet(packet)
        #expect(owner.ends == ["gone"])
        #expect(owner.packets == 0)
    }
}
