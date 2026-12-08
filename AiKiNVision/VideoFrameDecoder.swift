import AVFoundation
import CoreMedia
import UIKit
import VideoToolbox
import os

/// Decompresses HEVC CMSampleBuffers from the glasses stream into UIImages.
/// Follows Meta's CameraAccess sample pattern: lazy VTDecompressionSession,
/// software decoding so the session survives backgrounding, last-good-frame
/// held until a keyframe arrives after session (re)creation. Thread-safe.
final class VideoFrameDecoder: Sendable {
  private struct State {
    var session: VTDecompressionSession?
    var formatDescription: CMFormatDescription?
    var consecutiveFailures: Int = 0
    var lastGoodImage: UIImage?
    var awaitingKeyframe: Bool = false
  }

  private let state: OSAllocatedUnfairLock<State>
  private let ciContext: CIContext

  init() {
    self.state = OSAllocatedUnfairLock(uncheckedState: State())
    self.ciContext = CIContext()
  }

  func decode(_ sampleBuffer: CMSampleBuffer) -> UIImage? {
    guard CMSampleBufferGetDataBuffer(sampleBuffer) != nil,
      let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer)
    else {
      return state.withLockUnchecked { $0.lastGoodImage }
    }

    let isKeyframe = sampleBuffer.isHEVCKeyframe()

    let (session, awaitingKeyframe) = state.withLockUnchecked { state -> (VTDecompressionSession?, Bool) in
      if let currentFormat = state.formatDescription,
        let existingSession = state.session,
        !CMFormatDescriptionEqual(currentFormat, otherFormatDescription: formatDescription)
      {
        VTDecompressionSessionInvalidate(existingSession)
        state.session = nil
        state.formatDescription = nil
        state.consecutiveFailures = 0
        state.awaitingKeyframe = true
      }

      if let session = state.session {
        if VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: formatDescription) {
          return (session, state.awaitingKeyframe)
        }
        VTDecompressionSessionInvalidate(session)
        state.session = nil
        state.formatDescription = nil
        state.consecutiveFailures = 0
        state.awaitingKeyframe = true
      }

      var decoderSpec: CFDictionary?
      if #available(iOS 17.0, *) {
        decoderSpec =
          [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false
          ] as CFDictionary
      }

      let outputAttrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA
      ]

      var newSession: VTDecompressionSession?
      VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        formatDescription: formatDescription,
        decoderSpecification: decoderSpec,
        imageBufferAttributes: outputAttrs as CFDictionary,
        outputCallback: nil,
        decompressionSessionOut: &newSession)

      state.session = newSession
      state.formatDescription = formatDescription
      state.consecutiveFailures = 0
      state.awaitingKeyframe = true
      return (newSession, true)
    }

    if awaitingKeyframe && !isKeyframe {
      return state.withLockUnchecked { $0.lastGoodImage }
    }

    guard let session else {
      return state.withLockUnchecked { $0.lastGoodImage }
    }

    nonisolated(unsafe) var outputPixelBuffer: CVPixelBuffer?
    let decodeStatus = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sampleBuffer,
      flags: [],
      infoFlagsOut: nil
    ) { status, _, imageBuffer, _, _ in
      if status == noErr, let imageBuffer {
        outputPixelBuffer = imageBuffer
      }
    }

    if decodeStatus != noErr {
      return state.withLockUnchecked { state in
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= 3 {
          if let session = state.session {
            VTDecompressionSessionInvalidate(session)
          }
          state.session = nil
          state.formatDescription = nil
          state.consecutiveFailures = 0
          state.awaitingKeyframe = true
        }
        return state.lastGoodImage
      }
    }

    state.withLockUnchecked {
      $0.consecutiveFailures = 0
      if isKeyframe {
        $0.awaitingKeyframe = false
      }
    }

    guard let pixelBuffer = outputPixelBuffer else {
      return state.withLockUnchecked { $0.lastGoodImage }
    }

    let cgImage = ciContext.createCGImage(
      CIImage(cvPixelBuffer: pixelBuffer),
      from: CGRect(
        x: 0, y: 0,
        width: CVPixelBufferGetWidth(pixelBuffer),
        height: CVPixelBufferGetHeight(pixelBuffer)))

    guard let cgImage else {
      return state.withLockUnchecked { $0.lastGoodImage }
    }

    let image = UIImage(cgImage: cgImage)
    state.withLockUnchecked { $0.lastGoodImage = image }
    return image
  }
}

extension CMSampleBuffer {
  /// Returns true if any NAL unit in the buffer is an HEVC keyframe type.
  /// Keyframe NAL types: BLA (16-18), IDR (19-20), CRA (21).
  func isHEVCKeyframe() -> Bool {
    guard let dataBuffer = CMSampleBufferGetDataBuffer(self) else { return false }
    let totalLength = CMBlockBufferGetDataLength(dataBuffer)
    var offset = 0

    // NAL units are in HVCC format: 4-byte big-endian length prefix followed by NAL data.
    while offset + 4 < totalLength {
      var nalLengthBE: UInt32 = 0
      guard CMBlockBufferCopyDataBytes(dataBuffer, atOffset: offset, dataLength: 4, destination: &nalLengthBE) == kCMBlockBufferNoErr
      else { break }
      let nalLength = Int(UInt32(bigEndian: nalLengthBE))
      offset += 4

      guard nalLength > 0, offset + nalLength <= totalLength else { break }

      // HEVC NAL header byte 0: forbidden_zero_bit(1) | nal_unit_type(6) | nuh_layer_id MSB(1)
      var nalHeader: UInt8 = 0
      guard CMBlockBufferCopyDataBytes(dataBuffer, atOffset: offset, dataLength: 1, destination: &nalHeader) == kCMBlockBufferNoErr
      else { break }
      let nalUnitType = (nalHeader >> 1) & 0x3F

      if nalUnitType >= 16 && nalUnitType <= 21 {
        return true
      }

      offset += nalLength
    }

    return false
  }
}
