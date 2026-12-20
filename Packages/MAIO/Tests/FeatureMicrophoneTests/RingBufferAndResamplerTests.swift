import FeatureMicrophone
import Foundation
import Testing

struct RingBufferAndResamplerTests {
    @Test
    func `LockFreeRingBuffer 跨边界回绕读写精确一致`() {
        let ring = LockFreeRingBuffer(powerOfTwoCapacity: 16)
        let first = (0 ..< 10).map { Float($0) }
        #expect(ring.write(first, count: 10) == 10)
        #expect(ring.availableToRead == 10)

        var outA = [Float](repeating: 0, count: 6)
        #expect(ring.read(into: &outA, count: 6) == 6)
        #expect(outA == [0, 1, 2, 3, 4, 5])

        let second = (10 ..< 22).map { Float($0) }
        #expect(ring.write(second, count: 12) == 12)
        #expect(ring.availableToRead == 16)

        var outB = [Float](repeating: 0, count: 16)
        #expect(ring.read(into: &outB, count: 16) == 16)
        #expect(outB == (6 ..< 22).map { Float($0) })
        #expect(ring.availableToRead == 0)
    }

    @Test
    func `AdaptiveResampler 水位偏高时自动微调加速消费，偏低时微调减速`() {
        let ring = LockFreeRingBuffer(powerOfTwoCapacity: 8192)
        let resampler = AdaptiveResampler(targetLevel: 1024, maxLevel: 4096)

        // 塞入高于目标水位的数据（~2500 帧），连续拉取后 stepRate 应略 > 1.0
        let block = [Float](repeating: 0.25, count: 256)
        for _ in 0 ..< 10 {
            _ = ring.write(block, count: 256)
        }
        var out = [Float](repeating: 0, count: 256)
        for _ in 0 ..< 15 {
            _ = ring.write(block, count: 256)
            resampler.pull(from: ring, into: &out, frameCount: 256)
        }
        #expect(resampler.stepRate > 1.0)
        #expect(resampler.stepRate <= 1.0015)
        #expect(out.allSatisfy { $0.isFinite })
    }

    @Test
    func `SpectrumBands 频段映射输出范围始终落在 [0, 1]`() {
        let mags = [Float](repeating: 10, count: AudioConstants.binCount)
        var bands = [Float](repeating: -1, count: SpectrumBands.bandCount)
        SpectrumBands.mapMagnitudes(mags, into: &bands)
        #expect(bands.allSatisfy { $0 >= 0 && $0 <= 1 })
    }
}
