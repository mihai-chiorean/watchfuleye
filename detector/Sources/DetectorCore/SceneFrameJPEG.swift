// SceneFrameJPEG.swift
// Full-colour JPEG encoder for the on-request frame endpoint, on libjpeg-turbo's
// TurboJPEG API.
//
// libturbojpeg is opened with dlopen at first use instead of being linked. The
// detector is a 24/7 production process; a missing shared object must disable
// this one optional endpoint (503 no_frame, logged), never stop the detector
// from starting. The CTurboJPEG module that has sat unused in the package since
// the original port is deliberately not used for the same reason.
//
// Input is the tight NV12 frame from the C probe. NV12 -> planar I420 is a
// deinterleave of the UV plane (about 0.5 MB each) done here, off the streaming
// thread; the JPEG is then produced straight from the YUV planes with 4:2:0
// subsampling, so there is no RGB conversion anywhere.

import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

public enum SceneFrameJPEGError: Error, Equatable {
    case libraryUnavailable
    case invalidFrame
    case encodeFailed(String)
}

public final class TurboJPEGSceneFrameEncoder: SceneFrameJPEGEncoding, Sendable {
    private typealias InitFn = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias DestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias FreeFn = @convention(c) (UnsafeMutablePointer<UInt8>?) -> Void
    private typealias ErrorStrFn = @convention(c) () -> UnsafeMutablePointer<CChar>?
    private typealias CompressYUVPlanesFn = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
        Int32,
        UnsafePointer<Int32>?,
        Int32,
        Int32,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
        UnsafeMutablePointer<UInt>?,
        Int32,
        Int32
    ) -> Int32

    private struct Symbols: @unchecked Sendable {
        let initCompress: InitFn
        let destroy: DestroyFn
        let free: FreeFn
        let errorString: ErrorStrFn
        let compressYUVPlanes: CompressYUVPlanesFn
    }

    private static let libraryNames = [
        "libturbojpeg.so.0",
        "libturbojpeg.so",
        "libturbojpeg.dylib",
        "/opt/homebrew/lib/libturbojpeg.dylib",
    ]
    private static let subsampling420: Int32 = 2 // TJSAMP_420

    private static let symbols: Symbols? = {
        for name in libraryNames {
            guard let handle = dlopen(name, RTLD_NOW | RTLD_LOCAL) else { continue }
            guard
                let initSym = dlsym(handle, "tjInitCompress"),
                let destroySym = dlsym(handle, "tjDestroy"),
                let freeSym = dlsym(handle, "tjFree"),
                let errorSym = dlsym(handle, "tjGetErrorStr"),
                let compressSym = dlsym(handle, "tjCompressFromYUVPlanes")
            else {
                dlclose(handle)
                continue
            }
            return Symbols(
                initCompress: unsafeBitCast(initSym, to: InitFn.self),
                destroy: unsafeBitCast(destroySym, to: DestroyFn.self),
                free: unsafeBitCast(freeSym, to: FreeFn.self),
                errorString: unsafeBitCast(errorSym, to: ErrorStrFn.self),
                compressYUVPlanes: unsafeBitCast(compressSym, to: CompressYUVPlanesFn.self)
            )
        }
        return nil
    }()

    public init() {}

    /// Whether libturbojpeg could be opened in this process.
    public static var isAvailable: Bool { symbols != nil }

    public func encodeJPEG(_ frame: RawSceneFrame, quality: Int) throws -> [UInt8] {
        guard let lib = Self.symbols else { throw SceneFrameJPEGError.libraryUnavailable }
        let w = frame.width
        let h = frame.height
        guard w >= 2, h >= 2, w % 2 == 0, h % 2 == 0, frame.nv12.count == w * h * 3 / 2 else {
            throw SceneFrameJPEGError.invalidFrame
        }

        let chromaWidth = w / 2
        let chromaHeight = h / 2
        var u = [UInt8](repeating: 0, count: chromaWidth * chromaHeight)
        var v = [UInt8](repeating: 0, count: chromaWidth * chromaHeight)

        guard let handle = lib.initCompress() else {
            throw SceneFrameJPEGError.encodeFailed("tjInitCompress failed")
        }
        defer { _ = lib.destroy(handle) }

        var jpegPointer: UnsafeMutablePointer<UInt8>?
        var jpegSize: UInt = 0
        let status: Int32 = frame.nv12.withUnsafeBytes { raw -> Int32 in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            let uv = base + w * h
            u.withUnsafeMutableBufferPointer { uPlane in
                v.withUnsafeMutableBufferPointer { vPlane in
                    for index in 0 ..< chromaWidth * chromaHeight {
                        uPlane[index] = uv[2 * index]
                        vPlane[index] = uv[2 * index + 1]
                    }
                }
            }
            return u.withUnsafeBufferPointer { uPlane in
                v.withUnsafeBufferPointer { vPlane in
                    var planes: [UnsafePointer<UInt8>?] = [
                        base, uPlane.baseAddress, vPlane.baseAddress,
                    ]
                    var strides: [Int32] = [Int32(w), Int32(chromaWidth), Int32(chromaWidth)]
                    return planes.withUnsafeMutableBufferPointer { planesPointer in
                        strides.withUnsafeBufferPointer { stridesPointer in
                            lib.compressYUVPlanes(
                                handle,
                                planesPointer.baseAddress,
                                Int32(w),
                                stridesPointer.baseAddress,
                                Int32(h),
                                Self.subsampling420,
                                &jpegPointer,
                                &jpegSize,
                                Int32(quality),
                                0
                            )
                        }
                    }
                }
            }
        }

        defer { lib.free(jpegPointer) }
        guard status == 0, let jpegPointer, jpegSize > 0 else {
            let message = lib.errorString().map { String(cString: $0) } ?? "unknown"
            throw SceneFrameJPEGError.encodeFailed(message)
        }
        return Array(UnsafeBufferPointer(start: jpegPointer, count: Int(jpegSize)))
    }
}
