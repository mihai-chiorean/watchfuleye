internal import CoreImage
internal import Foundation
internal import MetalKit
internal import OSLog
internal import SwiftUI
internal import UIKit
@preconcurrency internal import WebRTC

protocol NativeOverlayRendering: AnyObject, RTCVideoRenderer, Sendable {
  func beginConnection()
  func bind(streamEpoch: UUID?)
  func authorizeRelay(_ authorized: Bool)
  @discardableResult func insert(metadata: DetectionFrame) -> BoundMetadataInsertion
  func evaluateFreshness() -> NativeLiveSessionState
  func stopRendering()
}

/// The sole foreign-concurrency boundary for decoded WebRTC frames.
///
/// WebRTC invokes `RTCVideoRenderer` from its decoder queue. UIKit and Metal
/// remain main-actor isolated; the callback only retains frames in a bounded
/// unfair-lock-protected queue. `draw(in:)` consumes one due frame, performs
/// the exact identity decision, renders video and any authorized boxes into
/// one drawable, and commits one command buffer.
@MainActor
final class AtomicWebRTCMetalView: MTKView, MTKViewDelegate, NativeOverlayRendering,
  @unchecked Sendable
{
  private struct PendingFrame {
    let frame: RTCVideoFrame
    let deadline: ContinuousClock.Instant
  }

  private struct LockedState {
    var authority = NativeOverlaySession()
    var relayAuthorized = false
    var frames: [PendingFrame] = []
    var overflowDropCount = 0
    var oversizedFrameDropCount = 0
    var needsBlackFrame = true
    var needsBoxlessRedraw = false
    var lastPresentedFrame: RTCVideoFrame?
    var inFlightFrameCount = 0
  }

  private final class RetainedFrame: @unchecked Sendable {
    let value: RTCVideoFrame
    init(_ value: RTCVideoFrame) { self.value = value }
  }

  private enum DrawWork {
    case black
    case frame(RTCVideoFrame, NativeOverlayDecision)
  }

  private struct OverlayVertex {
    let position: SIMD2<Float>
    let color: SIMD4<Float>
  }

  private static let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "SEVLabeler", category: "native-live")
  private nonisolated static let playoutDelay = Duration.milliseconds(250)
  // Nine queued + two GPU in-flight + one display-retained frame is the
  // absolute 12-frame / sub-64 MB ownership ceiling for the live overlay.
  nonisolated static let frameCapacity = 9
  nonisolated static let maxInFlightFrames = 2
  nonisolated static let retainedFrameHardCap = frameCapacity + maxInFlightFrames + 1
  nonisolated static let pixelBufferPoolByteCap = 64 * 1_024 * 1_024
  nonisolated static let maxRetainedFrameBytes =
    pixelBufferPoolByteCap / retainedFrameHardCap
  private static let overlayStrokeWidthPixels: CGFloat = 4

  private nonisolated let lockedState = OSAllocatedUnfairLock(initialState: LockedState())
  private let commandQueue: any MTLCommandQueue
  private let context: CIContext
  private let overlayPipeline: any MTLRenderPipelineState
  private let colorSpace = CGColorSpaceCreateDeviceRGB()
  private static let legendCompositeCacheCapacity = 8
  private var legendTiles: [Int: CIImage] = [:]
  private var legendCompositeCache: [[Int]: CIImage] = [:]
  private var legendCompositeCacheOrder: [[Int]] = []

  init() {
    guard let device = MTLCreateSystemDefaultDevice(),
      let commandQueue = device.makeCommandQueue()
    else {
      fatalError("Metal is required for native live video")
    }
    self.commandQueue = commandQueue
    context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    overlayPipeline = Self.makeOverlayPipeline(device: device)
    super.init(frame: .zero, device: device)
    legendTiles = Self.makeLegendTiles()
    framebufferOnly = false
    colorPixelFormat = .bgra8Unorm
    preferredFramesPerSecond = 60
    enableSetNeedsDisplay = false
    isPaused = false
    autoResizeDrawable = true
    backgroundColor = .black
    delegate = self
  }

  @available(*, unavailable)
  required init(coder _: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  nonisolated func setSize(_: CGSize) {}

  nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
    let now = ContinuousClock.now
    lockedState.withLock { state in
      guard let frame else {
        state.frames.removeAll(keepingCapacity: true)
        state.needsBlackFrame = true
        return
      }
      guard
        let pixelBuffer = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer,
        CVPixelBufferGetDataSize(pixelBuffer) <= Self.maxRetainedFrameBytes
      else {
        state.frames.removeAll(keepingCapacity: true)
        state.lastPresentedFrame = nil
        state.oversizedFrameDropCount += 1
        state.needsBlackFrame = true
        return
      }
      state.authority.receiveVideo(at: now)
      if state.frames.count >= Self.frameCapacity {
        state.frames.removeFirst()
        state.overflowDropCount += 1
      }
      state.frames.append(
        PendingFrame(frame: frame, deadline: now.advanced(by: Self.playoutDelay))
      )
    }
  }

  nonisolated func beginConnection() {
    lockedState.withLock { state in
      state.frames.removeAll(keepingCapacity: true)
      state.lastPresentedFrame = nil
      state.relayAuthorized = false
      state.needsBlackFrame = true
      state.needsBoxlessRedraw = false
      state.authority.beginConnection()
    }
  }

  nonisolated func bind(streamEpoch: UUID?) {
    lockedState.withLock { state in
      state.frames.removeAll(keepingCapacity: true)
      state.lastPresentedFrame = nil
      state.relayAuthorized = false
      state.needsBlackFrame = true
      state.needsBoxlessRedraw = false
      state.authority.bind(answerEpoch: streamEpoch)
    }
  }

  nonisolated func authorizeRelay(_ authorized: Bool) {
    lockedState.withLock { state in
      state.relayAuthorized = authorized && NativeOverlayBuildGate.permitsRendering
    }
  }

  @discardableResult
  nonisolated func insert(metadata: DetectionFrame) -> BoundMetadataInsertion {
    lockedState.withLock { state in
      let insertion = state.authority.insert(metadata, at: .now)
      switch insertion {
      case .rejected, .conflict:
        state.needsBoxlessRedraw = true
      case .inserted, .duplicate, .foreignEpoch:
        break
      }
      return insertion
    }
  }

  nonisolated func evaluateFreshness() -> NativeLiveSessionState {
    lockedState.withLock { state in
      let previous = state.authority.state
      state.authority.evaluateFreshness(at: .now)
      if state.authority.state == .reconnecting {
        state.frames.removeAll(keepingCapacity: true)
        state.lastPresentedFrame = nil
        state.needsBlackFrame = true
      } else if previous != .waitingMetadata, state.authority.state == .waitingMetadata {
        state.needsBoxlessRedraw = true
      }
      return state.authority.state
    }
  }

  nonisolated func stopRendering() {
    lockedState.withLock { state in
      state.frames.removeAll(keepingCapacity: true)
      state.lastPresentedFrame = nil
      state.relayAuthorized = false
      state.needsBlackFrame = true
      state.needsBoxlessRedraw = false
      state.authority.stop()
    }
  }

  func draw(in _: MTKView) {
    let work: DrawWork? = lockedState.withLock { state in
      if state.needsBlackFrame {
        state.needsBlackFrame = false
        return .black
      }
      if state.needsBoxlessRedraw, let frame = state.lastPresentedFrame,
        state.inFlightFrameCount < Self.maxInFlightFrames
      {
        state.needsBoxlessRedraw = false
        return .frame(frame, .clear(.missingMetadata))
      }
      let now = ContinuousClock.now
      guard state.inFlightFrameCount < Self.maxInFlightFrames else { return nil }
      guard let first = state.frames.first, first.deadline <= now else { return nil }
      let item = state.frames.removeFirst()
      let decision =
        state.relayAuthorized
        ? state.authority.decision(forNativeTimestamp: item.frame.timeStamp, at: now)
        : .clear(.transportNotRelay)
      state.lastPresentedFrame = item.frame
      return .frame(item.frame, decision)
    }
    guard let work, let drawable = currentDrawable,
      let commandBuffer = commandQueue.makeCommandBuffer()
    else { return }

    if case .black = work {
      renderBlack(to: drawable.texture, commandBuffer: commandBuffer)
      commandBuffer.present(drawable)
      commandBuffer.commit()
      return
    }
    guard case .frame(let frame, let decision) = work else { return }
    lockedState.withLock { $0.inFlightFrameCount += 1 }
    let retainedFrame = RetainedFrame(frame)
    commandBuffer.addCompletedHandler { [weak self, retainedFrame] _ in
      withExtendedLifetime(retainedFrame) {}
      self?.lockedState.withLock { state in
        state.inFlightFrameCount = max(0, state.inFlightFrameCount - 1)
      }
    }

    guard let pixelBuffer = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else {
      Self.logger.error("Decoded WebRTC frame has no CVPixelBuffer; clearing drawable")
      renderBlack(to: drawable.texture, commandBuffer: commandBuffer)
      commandBuffer.present(drawable)
      commandBuffer.commit()
      return
    }

    let textureSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
    let sourceSize = CGSize(width: Int(frame.width), height: Int(frame.height))
    let rotatedSize = Self.rotatedSize(sourceSize, rotation: frame.rotation)
    let target = Self.aspectFit(source: rotatedSize, destination: textureSize)
    let legendItems: [LiveDetectionLegendItem]
    if case .boxes(let detections) = decision {
      legendItems = LiveDetectionLegendItem.current(in: detections)
    } else {
      legendItems = []
    }
    renderVideo(
      pixelBuffer,
      rotation: frame.rotation,
      target: target,
      legendItems: legendItems,
      texture: drawable.texture,
      commandBuffer: commandBuffer
    )

    if case .boxes(let detections) = decision {
      renderBoxes(
        detections,
        sourceSize: sourceSize,
        rotation: frame.rotation,
        target: target,
        texture: drawable.texture,
        commandBuffer: commandBuffer
      )
    }
    commandBuffer.present(drawable)
    commandBuffer.commit()
  }

  func mtkView(_: MTKView, drawableSizeWillChange _: CGSize) {}

  private func renderBlack(
    to texture: any MTLTexture,
    commandBuffer: any MTLCommandBuffer
  ) {
    let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
    context.render(
      CIImage(color: .black).cropped(to: bounds),
      to: texture,
      commandBuffer: commandBuffer,
      bounds: bounds,
      colorSpace: colorSpace
    )
  }

  private func renderVideo(
    _ pixelBuffer: CVPixelBuffer,
    rotation: RTCVideoRotation,
    target: CGRect,
    legendItems: [LiveDetectionLegendItem],
    texture: any MTLTexture,
    commandBuffer: any MTLCommandBuffer
  ) {
    let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
    var image = CIImage(cvPixelBuffer: pixelBuffer).oriented(Self.exifOrientation(rotation))
    image = image.transformed(
      by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
    )
    let scale = min(target.width / image.extent.width, target.height / image.extent.height)
    image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    image = image.transformed(
      by: CGAffineTransform(translationX: target.minX, y: target.minY)
    )
    var composite = image.composited(over: CIImage(color: .black).cropped(to: bounds))
    if let legend = legendImage(for: legendItems) {
      let margin: CGFloat = 20
      let translated = legend.transformed(
        by: CGAffineTransform(
          translationX: max(0, bounds.maxX - legend.extent.width - margin),
          y: max(0, bounds.maxY - legend.extent.height - margin)
        )
      )
      composite = translated.composited(over: composite)
    }
    context.render(
      composite,
      to: texture,
      commandBuffer: commandBuffer,
      bounds: bounds,
      colorSpace: colorSpace
    )
  }

  private func renderBoxes(
    _ detections: [LiveDetection],
    sourceSize: CGSize,
    rotation: RTCVideoRotation,
    target: CGRect,
    texture: any MTLTexture,
    commandBuffer: any MTLCommandBuffer
  ) {
    let vertices = detections.flatMap {
      Self.vertices(
        for: $0,
        sourceSize: sourceSize,
        rotation: rotation,
        target: target,
        textureSize: CGSize(width: texture.width, height: texture.height)
      )
    }
    guard !vertices.isEmpty else { return }

    let descriptor = MTLRenderPassDescriptor()
    descriptor.colorAttachments[0].texture = texture
    descriptor.colorAttachments[0].loadAction = .load
    descriptor.colorAttachments[0].storeAction = .store
    guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
      return
    }
    encoder.setRenderPipelineState(overlayPipeline)
    encoder.setVertexBytes(
      vertices,
      length: MemoryLayout<OverlayVertex>.stride * vertices.count,
      index: 0
    )
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
    encoder.endEncoding()
  }

  private static func vertices(
    for detection: LiveDetection,
    sourceSize: CGSize,
    rotation: RTCVideoRotation,
    target: CGRect,
    textureSize: CGSize
  ) -> [OverlayVertex] {
    let corners = [
      CGPoint(x: detection.x, y: detection.y),
      CGPoint(x: detection.x + detection.w, y: detection.y),
      CGPoint(x: detection.x + detection.w, y: detection.y + detection.h),
      CGPoint(x: detection.x, y: detection.y + detection.h),
    ].map { rotate($0, sourceSize: sourceSize, rotation: rotation) }
    let rotated = rotatedSize(sourceSize, rotation: rotation)
    let screen = corners.map {
      CGPoint(
        x: target.minX + ($0.x / rotated.width) * target.width,
        y: target.minY + ($0.y / rotated.height) * target.height
      )
    }
    let minX = screen.map(\.x).min() ?? 0
    let maxX = screen.map(\.x).max() ?? 0
    let minY = screen.map(\.y).min() ?? 0
    let maxY = screen.map(\.y).max() ?? 0
    let stroke = overlayStrokeWidthPixels
    let halfStroke = stroke / 2
    let color = overlayColor(detection.overlayTint)
    let edgeRects = [
      CGRect(
        x: minX - halfStroke, y: minY - halfStroke, width: maxX - minX + stroke, height: stroke),
      CGRect(
        x: minX - halfStroke, y: maxY - halfStroke, width: maxX - minX + stroke, height: stroke),
      CGRect(
        x: minX - halfStroke, y: minY - halfStroke, width: stroke, height: maxY - minY + stroke),
      CGRect(
        x: maxX - halfStroke, y: minY - halfStroke, width: stroke, height: maxY - minY + stroke),
    ]
    return edgeRects.flatMap { quadVertices(for: $0, color: color, textureSize: textureSize) }
  }

  private static func quadVertices(
    for rect: CGRect,
    color: SIMD4<Float>,
    textureSize: CGSize
  ) -> [OverlayVertex] {
    let points = [
      CGPoint(x: rect.minX, y: rect.minY),
      CGPoint(x: rect.maxX, y: rect.minY),
      CGPoint(x: rect.minX, y: rect.maxY),
      CGPoint(x: rect.maxX, y: rect.maxY),
    ]
    let order = [0, 2, 1, 1, 2, 3]
    return order.map { index in
      let point = points[index]
      return OverlayVertex(
        position: SIMD2(
          Float((point.x / textureSize.width) * 2 - 1),
          Float(1 - (point.y / textureSize.height) * 2)
        ),
        color: color
      )
    }
  }

  private static func rotate(
    _ point: CGPoint,
    sourceSize: CGSize,
    rotation: RTCVideoRotation
  ) -> CGPoint {
    switch rotation {
    case ._90: CGPoint(x: sourceSize.height - point.y, y: point.x)
    case ._180: CGPoint(x: sourceSize.width - point.x, y: sourceSize.height - point.y)
    case ._270: CGPoint(x: point.y, y: sourceSize.width - point.x)
    case ._0: point
    @unknown default: point
    }
  }

  private static func rotatedSize(_ source: CGSize, rotation: RTCVideoRotation) -> CGSize {
    switch rotation {
    case ._90, ._270: CGSize(width: source.height, height: source.width)
    case ._0, ._180: source
    @unknown default: source
    }
  }

  private static func aspectFit(source: CGSize, destination: CGSize) -> CGRect {
    guard source.width > 0, source.height > 0 else { return .zero }
    let scale = min(destination.width / source.width, destination.height / source.height)
    let size = CGSize(width: source.width * scale, height: source.height * scale)
    return CGRect(
      x: (destination.width - size.width) / 2,
      y: (destination.height - size.height) / 2,
      width: size.width,
      height: size.height
    )
  }

  private static func exifOrientation(_ rotation: RTCVideoRotation) -> CGImagePropertyOrientation {
    switch rotation {
    case ._90: .right
    case ._180: .down
    case ._270: .left
    case ._0: .up
    @unknown default: .up
    }
  }

  private static func overlayColor(_ tint: LiveDetectionTint) -> SIMD4<Float> {
    switch tint {
    case .teal: SIMD4(0.12, 0.84, 0.70, 1)
    case .amber: SIMD4(1, 0.69, 0.22, 1)
    case .blue: SIMD4(0.35, 0.72, 1, 1)
    }
  }

  private func legendImage(for items: [LiveDetectionLegendItem]) -> CIImage? {
    guard !items.isEmpty else { return nil }
    let key = items.map(\.classId)
    if let cached = legendCompositeCache[key] {
      return cached
    }

    var x: CGFloat = 0
    var composite: CIImage?
    for item in items {
      guard let tile = legendTiles[item.classId] else { return nil }
      let translated = tile.transformed(by: CGAffineTransform(translationX: x, y: 0))
      composite = composite.map { translated.composited(over: $0) } ?? translated
      x += tile.extent.width + 8
    }
    guard let composite else { return nil }
    cacheLegendComposite(composite, for: key)
    return composite
  }

  private func cacheLegendComposite(_ image: CIImage, for key: [Int]) {
    if legendCompositeCache.count >= Self.legendCompositeCacheCapacity,
      let oldest = legendCompositeCacheOrder.first
    {
      legendCompositeCache.removeValue(forKey: oldest)
      legendCompositeCacheOrder.removeFirst()
    }
    legendCompositeCache[key] = image
    legendCompositeCacheOrder.append(key)
  }

  private static func makeLegendTiles() -> [Int: CIImage] {
    Dictionary(uniqueKeysWithValues: LiveDetectionLegendItem.renderableCatalog.compactMap { item in
      makeLegendTile(for: item).map { (item.classId, $0) }
    })
  }

  private static func makeLegendTile(for item: LiveDetectionLegendItem) -> CIImage? {
    let font = UIFont.systemFont(ofSize: 28, weight: .semibold)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: UIColor.white,
    ]
    let markerSize: CGFloat = 22
    let markerGap: CGFloat = 10
    let horizontalPadding: CGFloat = 20
    let verticalPadding: CGFloat = 14
    let textSize = (item.label as NSString).size(withAttributes: attributes)
    let size = CGSize(
      width: ceil(markerSize + markerGap + textSize.width + horizontalPadding * 2),
      height: ceil(max(markerSize, textSize.height) + verticalPadding * 2)
    )
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = false
    let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      UIColor.black.withAlphaComponent(0.72).setFill()
      UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
        .fill()

      let markerY = (size.height - markerSize) / 2
      legendColor(item.tint).setFill()
      UIBezierPath(
        roundedRect: CGRect(
          x: horizontalPadding,
          y: markerY,
          width: markerSize,
          height: markerSize
        ),
        cornerRadius: 4
      ).fill()
      (item.label as NSString).draw(
        at: CGPoint(
          x: horizontalPadding + markerSize + markerGap,
          y: (size.height - textSize.height) / 2
        ),
        withAttributes: attributes
      )
    }
    guard let cgImage = image.cgImage else { return nil }
    return CIImage(cgImage: cgImage)
  }

  private static func legendColor(_ tint: LiveDetectionTint) -> UIColor {
    switch tint {
    case .teal: UIColor(red: 0.12, green: 0.84, blue: 0.70, alpha: 1)
    case .amber: UIColor(red: 1, green: 0.69, blue: 0.22, alpha: 1)
    case .blue: UIColor(red: 0.35, green: 0.72, blue: 1, alpha: 1)
    }
  }

  private static func makeOverlayPipeline(device: any MTLDevice) -> any MTLRenderPipelineState {
    do {
      guard let library = device.makeDefaultLibrary() else {
        fatalError("Unable to load native overlay Metal library")
      }
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = library.makeFunction(name: "overlayVertex")
      descriptor.fragmentFunction = library.makeFunction(name: "overlayFragment")
      descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
      return try device.makeRenderPipelineState(descriptor: descriptor)
    } catch {
      fatalError("Unable to create native overlay pipeline: \(error)")
    }
  }
}

@MainActor
struct AtomicWebRTCView: UIViewRepresentable {
  let renderer: AtomicWebRTCMetalView

  func makeUIView(context _: Context) -> AtomicWebRTCMetalView { renderer }

  func updateUIView(_: AtomicWebRTCMetalView, context _: Context) {}
}
