import SwiftUI
import Metal
import MetalKit
import CoreVideo
import simd

/// Aspect-fit rectangle of the video inside a container size.
/// Shared by the Metal viewport and touch normalisation so they agree.
func aspectFitRect(container: CGSize, videoWidth: Int, videoHeight: Int) -> CGRect {
    guard container.width > 0, container.height > 0, videoWidth > 0, videoHeight > 0 else {
        return CGRect(origin: .zero, size: container)
    }
    let scale = min(container.width / CGFloat(videoWidth),
                    container.height / CGFloat(videoHeight))
    let w = CGFloat(videoWidth) * scale
    let h = CGFloat(videoHeight) * scale
    return CGRect(x: (container.width - w) / 2,
                  y: (container.height - h) / 2,
                  width: w, height: h)
}

/// Holds the latest decoded frame and hands it to the Metal view.
/// Written from the decode queue, read on the main thread.
final class VideoFrameStore {
    private let lock = NSLock()
    private var pixelBuffer: CVPixelBuffer?
    var onNewFrame: (() -> Void)?

    func store(_ buffer: CVPixelBuffer) {
        lock.lock()
        pixelBuffer = buffer
        lock.unlock()
        onNewFrame?()
    }

    func latest() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return pixelBuffer
    }

    func clear() {
        lock.lock()
        pixelBuffer = nil
        lock.unlock()
        onNewFrame?() // trigger a redraw so the stale frame is cleared
    }
}

struct MetalVideoView: UIViewRepresentable {
    let frameStore: VideoFrameStore
    var onError: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(frameStore: frameStore, onError: onError)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        // Never assign nil: MTKView may assert. If Metal is
        // unavailable, keep the view's own device and let draw()
        // present the clear colour; the error is shown in the UI.
        if let device = context.coordinator.device {
            view.device = device
        }
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.preferredFramesPerSecond = 60
        view.isUserInteractionEnabled = false
        context.coordinator.attach(view: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    final class Coordinator: NSObject, MTKViewDelegate {
        let device: MTLDevice?
        private let frameStore: VideoFrameStore
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var samplerState: MTLSamplerState?
        private var textureCache: CVMetalTextureCache?
        private weak var metalView: MTKView?

        init(frameStore: VideoFrameStore, onError: ((String) -> Void)? = nil) {
            self.frameStore = frameStore
            self.device = MTLCreateSystemDefaultDevice()
            super.init()
            guard let device else {
                DispatchQueue.main.async { onError?("Metalデバイスを取得できませんでした") }
                return
            }
            commandQueue = device.makeCommandQueue()

            var cache: CVMetalTextureCache?
            _ = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            textureCache = cache

            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            samplerState = device.makeSamplerState(descriptor: samplerDescriptor)

            // Shader compilation can be slow/fail in restricted
            // environments; do it off the launch path and report
            // failure instead of crashing or blocking startup.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
                    let descriptor = MTLRenderPipelineDescriptor()
                    descriptor.vertexFunction = library.makeFunction(name: "zid_vertex")
                    descriptor.fragmentFunction = library.makeFunction(name: "zid_fragment")
                    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                    let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
                    DispatchQueue.main.async {
                        self?.pipelineState = pipeline
                        self?.metalView?.setNeedsDisplay()
                    }
                } catch {
                    DispatchQueue.main.async {
                        onError?("Metalシェーダ初期化失敗: \(error.localizedDescription)")
                    }
                }
            }

            frameStore.onNewFrame = { [weak self] in
                DispatchQueue.main.async {
                    self?.metalView?.setNeedsDisplay()
                }
            }
        }

        func attach(view: MTKView) {
            metalView = view
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let commandQueue,
                  let drawable = view.currentDrawable,
                  let passDescriptor = view.currentRenderPassDescriptor,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
            else { return }

            // No frame (e.g. after disconnect): present the cleared
            // drawable instead of leaving the last frame on screen.
            guard let pipelineState,
                  let samplerState,
                  let textureCache,
                  let pixelBuffer = frameStore.latest()
            else {
                encoder.endEncoding()
                commandBuffer.present(drawable)
                commandBuffer.commit()
                return
            }

            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard width > 0, height > 0 else {
                encoder.endEncoding()
                commandBuffer.present(drawable)
                commandBuffer.commit()
                return
            }

            var yTextureRef: CVMetalTexture?
            var uvTextureRef: CVMetalTexture?
            let yStatus = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil,
                .r8Unorm, width, height, 0, &yTextureRef)
            let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil,
                .rg8Unorm, width / 2, height / 2, 1, &uvTextureRef)

            guard yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
                  let yTextureRef, let uvTextureRef,
                  let yTexture = CVMetalTextureGetTexture(yTextureRef),
                  let uvTexture = CVMetalTextureGetTexture(uvTextureRef)
            else {
                encoder.endEncoding()
                commandBuffer.present(drawable)
                commandBuffer.commit()
                return
            }

            // Letterbox viewport matching aspectFitRect (drawable pixels).
            let drawableSize = view.drawableSize
            let fit = aspectFitRect(container: drawableSize, videoWidth: width, videoHeight: height)
            encoder.setViewport(MTLViewport(
                originX: Double(fit.origin.x),
                originY: Double(fit.origin.y),
                width: Double(fit.width),
                height: Double(fit.height),
                znear: 0, zfar: 1))

            var matrix = Self.colorMatrix(for: pixelBuffer)
            var offset = simd_float3(16.0 / 255.0, 0.5, 0.5) // limited range

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentTexture(yTexture, index: 0)
            encoder.setFragmentTexture(uvTexture, index: 1)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            encoder.setFragmentBytes(&matrix, length: MemoryLayout<simd_float3x3>.size, index: 0)
            encoder.setFragmentBytes(&offset, length: MemoryLayout<simd_float3>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            // Keep the CVMetalTextures alive until the GPU is done.
            let retained = [yTextureRef, uvTextureRef]
            commandBuffer.addCompletedHandler { _ in _ = retained }
            commandBuffer.present(drawable)
            commandBuffer.commit()

            CVMetalTextureCacheFlush(textureCache, 0)
        }

        /// YCbCr -> RGB matrix (limited range), chosen from the pixel
        /// buffer's matrix attachment; defaults to BT.709.
        private static func colorMatrix(for pixelBuffer: CVPixelBuffer) -> simd_float3x3 {
            var is601 = false
            if let attachment = CVBufferCopyAttachment(
                pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String {
                is601 = attachment == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
            }
            if is601 {
                // Columns are the Y, Cb, Cr coefficient vectors.
                return simd_float3x3(columns: (
                    simd_float3(1.164, 1.164, 1.164),
                    simd_float3(0.0, -0.392, 2.017),
                    simd_float3(1.596, -0.813, 0.0)
                ))
            }
            return simd_float3x3(columns: (
                simd_float3(1.164, 1.164, 1.164),
                simd_float3(0.0, -0.213, 2.115),
                simd_float3(1.793, -0.533, 0.0)
            ))
        }

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VSOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex VSOut zid_vertex(uint vid [[vertex_id]]) {
            float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
            float2 p = positions[vid];
            VSOut out;
            out.position = float4(p, 0.0, 1.0);
            out.uv = float2((p.x + 1.0) * 0.5, 1.0 - (p.y + 1.0) * 0.5);
            return out;
        }

        fragment float4 zid_fragment(VSOut in [[stage_in]],
                                     texture2d<float> yTex [[texture(0)]],
                                     texture2d<float> uvTex [[texture(1)]],
                                     sampler s [[sampler(0)]],
                                     constant float3x3 &matrix [[buffer(0)]],
                                     constant float3 &offset [[buffer(1)]]) {
            float y = yTex.sample(s, in.uv).r;
            float2 cbcr = uvTex.sample(s, in.uv).rg;
            float3 rgb = matrix * (float3(y, cbcr.x, cbcr.y) - offset);
            return float4(rgb, 1.0);
        }
        """
    }
}
