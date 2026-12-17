import Foundation
import Metal

// MARK: - CPU benchmark

/// Integer "xorshift" work on every core for a fixed time. Reports millions of
/// iterations per second. Only meant to be compared with itself (e.g. cold vs hot phone).
enum CPUBench {
    static func run(durationMs: Int) -> [String: Any] {
        let threads = max(ProcessInfo.processInfo.activeProcessorCount, 1)
        let counts = UnsafeMutablePointer<UInt64>.allocate(capacity: threads)
        counts.initialize(repeating: 0, count: threads)
        defer { counts.deallocate() }

        let thermalBefore = thermalName(ProcessInfo.processInfo.thermalState)
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + UInt64(durationMs) * 1_000_000

        DispatchQueue.concurrentPerform(iterations: threads) { t in
            var x: UInt64 = 0x9E37_79B9_7F4A_7C15 &+ UInt64(t)
            var n: UInt64 = 0
            var sink: UInt64 = 0
            while true {
                for _ in 0..<100_000 {
                    x ^= x << 13
                    x ^= x >> 7
                    x ^= x << 17
                    sink = sink &+ x
                }
                n += 100_000
                if DispatchTime.now().uptimeNanoseconds >= deadline { break }
            }
            if sink == 0x1234_5678 { n &+= 1 }   // keeps the optimizer from deleting the loop
            counts[t] = n
        }

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        var total: UInt64 = 0
        for i in 0..<threads { total &+= counts[i] }
        return [
            "threads": threads,
            "elapsed_s": elapsed,
            "mops": Double(total) / elapsed / 1e6,
            "thermal_before": thermalBefore,
            "thermal_after": thermalName(ProcessInfo.processInfo.thermalState),
        ]
    }
}

// MARK: - GPU benchmark (Metal)

/// Runs a fused-multiply-add kernel in a loop and reports GFLOPS (fp32).
/// The Metal source is compiled on the phone when first used.
final class GPUBench {
    static let shared = GPUBench()

    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var pipeline: MTLComputePipelineState?
    private var buffer: MTLBuffer?
    private var setupError: String?
    private let runLock = NSLock()

    private let gridThreads = 1 << 20
    private let itersPerThread: UInt32 = 2048

    var deviceName: String { device?.name ?? "none" }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void fma_bench(device float4 *out [[buffer(0)]],
                          constant uint &iters [[buffer(1)]],
                          uint gid [[thread_position_in_grid]]) {
        float4 a0 = float4(float(gid & 255u) * 0.001f + 0.5f);
        float4 a1 = a0 + 0.1f;
        float4 a2 = a0 + 0.2f;
        float4 a3 = a0 + 0.3f;
        const float4 b = float4(0.9999f);
        const float4 c = float4(0.0001f);
        for (uint i = 0u; i < iters; i++) {
            a0 = fma(a0, b, c);
            a1 = fma(a1, b, c);
            a2 = fma(a2, b, c);
            a3 = fma(a3, b, c);
        }
        out[gid] = a0 + a1 + a2 + a3;
    }
    """

    private init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        guard let device = device else {
            setupError = "no Metal device"
            return
        }
        do {
            let lib = try device.makeLibrary(source: GPUBench.source, options: nil)
            guard let fn = lib.makeFunction(name: "fma_bench") else {
                setupError = "kernel not found"
                return
            }
            pipeline = try device.makeComputePipelineState(function: fn)
            buffer = device.makeBuffer(length: gridThreads * 16, options: .storageModeShared)
        } catch {
            setupError = "Metal setup failed: \(error.localizedDescription)"
        }
    }

    func run(durationMs: Int) -> [String: Any] {
        runLock.lock()
        defer { runLock.unlock() }

        if let e = setupError { return ["error": e] }
        guard let queue = queue, let pipeline = pipeline, let buffer = buffer else {
            return ["error": "Metal not ready"]
        }

        let thermalBefore = thermalName(ProcessInfo.processInfo.thermalState)
        var iters = itersPerThread
        let width = min(pipeline.maxTotalThreadsPerThreadgroup, 256)
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + UInt64(durationMs) * 1_000_000
        var dispatches = 0

        while DispatchTime.now().uptimeNanoseconds < deadline {
            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                return ["error": "could not create Metal command buffer"]
            }
            enc.setComputePipelineState(pipeline)
            enc.setBuffer(buffer, offset: 0, index: 0)
            enc.setBytes(&iters, length: MemoryLayout<UInt32>.size, index: 1)
            enc.dispatchThreads(MTLSize(width: gridThreads, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if cb.status != .completed {
                let why = cb.error?.localizedDescription ?? "unknown"
                return ["error": "GPU job failed (is the app in front with the screen on?): \(why)"]
            }
            dispatches += 1
        }

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        // per thread per iteration: 4 accumulators x 4 lanes x 2 flops (fused multiply-add)
        let flops = Double(dispatches) * Double(gridThreads) * Double(itersPerThread) * 32.0
        return [
            "gpu": device?.name ?? "unknown",
            "dispatches": dispatches,
            "elapsed_s": elapsed,
            "gflops": flops / elapsed / 1e9,
            "thermal_before": thermalBefore,
            "thermal_after": thermalName(ProcessInfo.processInfo.thermalState),
        ]
    }
}
