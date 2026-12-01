import Accelerate
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CoreVideo
import Foundation

/// Metric depth for one model frame, row-major, top row first. `inf` where infinitely far.
struct DepthMap {
    let width: Int
    let height: Int
    var meters: [Float]
}

/// Depth Pro 2 (unbuffered, window 4) on the GPU, plus the field-of-view model for the focal length.
/// Not thread-safe: call `depth(_:)` from one queue.
final class DepthModel {
    static let fovSamples = 16

    let width: Int
    let height: Int
    private let model: MLModel
    private let fovModel: MLModel
    private var state: MLState
    private var verticalFOVs: [Float] = []

    private let input: MLMultiArray
    private let fovInput: MLMultiArray
    private let scaled: CVPixelBuffer
    private let fovScaled: CVPixelBuffer
    private var planes: [vImage_Buffer]  // B, G, R, A of the scaled frame, 8-bit, reused
    private var fovPlanes: [vImage_Buffer]
    private var inverseF: [Float]

    init(depthURL: URL, fovURL: URL, size: ModelSize) throws {
        width = size.width
        height = size.height
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        config.functionName = "res_\(size.rawValue)"
        model = try MLModel(contentsOf: depthURL, configuration: config)
        state = model.makeState()

        let fovConfig = MLModelConfiguration()
        fovConfig.computeUnits = .cpuAndGPU
        fovModel = try MLModel(contentsOf: fovURL, configuration: fovConfig)

        input = try MLMultiArray(shape: [1, 3, height, width].map { NSNumber(value: $0) }, dataType: .float16)
        fovInput = try MLMultiArray(shape: [1, 3, 512, 896], dataType: .float16)
        scaled = try Self.makeBuffer(width, height)
        fovScaled = try Self.makeBuffer(896, 512)
        planes = try Self.makePlanes(width, height)
        fovPlanes = try Self.makePlanes(896, 512)
        inverseF = [Float](repeating: 0, count: width * height)
    }

    deinit {
        for p in planes + fovPlanes { free(p.data) }
    }

    /// Forget earlier frames (after a camera switch) and measure the field of view again.
    func reset() {
        state = model.makeState()
        verticalFOVs = []
    }

    /// Depth for a 16:9 frame whose extent starts at the origin.
    func depth(_ frame: CIImage, context: CIContext) throws -> DepthMap {
        if verticalFOVs.count < Self.fovSamples {  // like Apple's demo: median of the first 16 frames
            try fill(fovInput, from: frame, via: fovScaled, context: context)
            let out = try fovModel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["frame": fovInput]))
            if let fov = out.featureValue(for: "fov")?.multiArrayValue {
                verticalFOVs.append(fov[1].floatValue)
            }
        }

        try fill(input, from: frame, via: scaled, context: context)
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["frame": input]), using: state)
        guard let inverse = out.featureValue(for: "inverse_depth")?.multiArrayValue else {
            throw NSError(domain: "DepthKey", code: 1, userInfo: [NSLocalizedDescriptionKey: "No inverse_depth output"])
        }

        // depth = focal / (width * inverse depth), as in Apple's package README
        let scale = focalPixels() / Float(width)
        let count = width * height
        var meters = [Float](repeating: .infinity, count: count)
        let rowStride = inverse.strides[1].intValue
        let colStride = inverse.strides[2].intValue
        guard inverse.dataType == .float16, colStride == 1 else {
            for y in 0..<height {
                for x in 0..<width {
                    let v = inverse[[0, y, x] as [NSNumber]].floatValue
                    if v > 0 { meters[y * width + x] = scale / v }
                }
            }
            return DepthMap(width: width, height: height, meters: meters)
        }
        inverse.withUnsafeMutableBytes { raw, _ in
            inverseF.withUnsafeMutableBufferPointer { f in
                var src = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(height),
                                        width: vImagePixelCount(width), rowBytes: rowStride * 2)
                var dst = vImage_Buffer(data: f.baseAddress, height: vImagePixelCount(height),
                                        width: vImagePixelCount(width), rowBytes: width * 4)
                vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                // zero (and the odd negative) means infinitely far: scale / 0 gives inf
                var tiny = Float.leastNonzeroMagnitude, s = scale
                vDSP_vthres(f.baseAddress!, 1, &tiny, f.baseAddress!, 1, vDSP_Length(count))
                meters.withUnsafeMutableBufferPointer { m in
                    vDSP_svdiv(&s, f.baseAddress!, 1, m.baseAddress!, 1, vDSP_Length(count))
                }
            }
        }
        return DepthMap(width: width, height: height, meters: meters)
    }

    private func focalPixels() -> Float {
        let fovs = verticalFOVs.sorted()
        let v = fovs.isEmpty ? 60 : fovs[(fovs.count - 1) / 2]
        return 0.5 * Float(height) / tan(v * .pi / 180 / 2)
    }

    /// Scale `frame` into `buffer`, then write it as RGB float16 in [0, 1], planar (1, 3, H, W).
    private func fill(_ array: MLMultiArray, from frame: CIImage, via buffer: CVPixelBuffer, context: CIContext) throws {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = frame
        lanczos.scale = Float(Double(h) / frame.extent.height)
        lanczos.aspectRatio = Float((Double(w) / Double(h)) / (frame.extent.width / frame.extent.height))
        guard let small = lanczos.outputImage else { return }
        context.render(small, to: buffer, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var src = vImage_Buffer(data: CVPixelBufferGetBaseAddress(buffer), height: vImagePixelCount(h),
                                width: vImagePixelCount(w), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        var p = buffer === fovScaled ? fovPlanes : planes
        // BGRA -> four 8-bit planes, then R, G, B -> float16 in [0, 1], straight into the array
        vImageConvert_ARGB8888toPlanar8(&src, &p[0], &p[1], &p[2], &p[3], vImage_Flags(kvImageNoFlags))
        let plane = array.strides[1].intValue, row = array.strides[2].intValue
        let dst = array.dataPointer.assumingMemoryBound(to: Float16.self)
        for (channel, source) in [2, 1, 0].enumerated() {  // R, G, B
            var out = vImage_Buffer(data: dst + channel * plane, height: vImagePixelCount(h),
                                    width: vImagePixelCount(w), rowBytes: row * 2)
            vImageConvert_Planar8toPlanar16F(&p[source], &out, vImage_Flags(kvImageNoFlags))
        }
    }

    private static func makePlanes(_ width: Int, _ height: Int) throws -> [vImage_Buffer] {
        try (0..<4).map { _ in
            var b = vImage_Buffer()
            let e = vImageBuffer_Init(&b, vImagePixelCount(height), vImagePixelCount(width), 8, vImage_Flags(kvImageNoFlags))
            guard e == kvImageNoError else {
                throw NSError(domain: "DepthKey", code: e, userInfo: [NSLocalizedDescriptionKey: "Cannot allocate image planes"])
            }
            return b
        }
    }

    private static func makeBuffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw NSError(domain: "DepthKey", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Cannot allocate a frame buffer"])
        }
        return buffer
    }
}
