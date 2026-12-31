@testable import FeatureKeys
import MAIOKit
import MAIOTesting
import Testing

/// 远程桌面在前台时转发 Caps（ADR-0035）
struct CapsForwarderTests {
    private let poster = RecordingPoster()
    private let down = SyntheticEvent.key(keyCode: 57, isDown: true)
    private let up = SyntheticEvent.key(keyCode: 57, isDown: false)

    @Test func `forwards press and release while remote`() {
        let forwarder = CapsForwarder(poster: poster, isRemote: true)
        forwarder.capsChanged(held: true)
        #expect(poster.events == [down])
        forwarder.capsChanged(held: false)
        #expect(poster.events == [down, up])
    }

    @Test func `sends nothing locally`() {
        let forwarder = CapsForwarder(poster: poster)
        forwarder.capsChanged(held: true)
        forwarder.capsChanged(held: false)
        #expect(poster.events.isEmpty)
    }

    @Test func `leaving remote while held releases once`() {
        let forwarder = CapsForwarder(poster: poster, isRemote: true)
        forwarder.capsChanged(held: true)
        forwarder.setRemote(false)
        forwarder.capsChanged(held: false)
        #expect(poster.events == [down, up])
    }

    @Test func `press that started locally is not forwarded`() {
        let forwarder = CapsForwarder(poster: poster)
        forwarder.capsChanged(held: true)
        forwarder.setRemote(true)
        forwarder.capsChanged(held: false)
        #expect(poster.events.isEmpty)
    }
}
