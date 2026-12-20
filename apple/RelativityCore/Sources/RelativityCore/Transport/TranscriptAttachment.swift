import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AttachmentError: LocalizedError {
  case invalidChunk, invalidImage
  var errorDescription: String? {
    switch self {
    case .invalidChunk: "Invalid or incomplete attachment."
    case .invalidImage: "Unsupported or damaged image."
    }
  }
}

struct AttachmentBuffer {
  private(set) var data = Data()
  private var total: Int64?

  mutating func append(_ result: JSONValue) throws -> Bool {
    guard let size = result["total"]?.int64Value, (0...16_777_216).contains(size),
      total == nil || total == size,
      let encoded = result["data"]?.stringValue, encoded.utf8.count <= 512 * 1024,
      let bytes = Data(base64Encoded: encoded), !bytes.isEmpty || size == 0,
      data.count + bytes.count <= size
    else { throw AttachmentError.invalidChunk }
    total = size
    data.append(bytes)
    return data.count == size
  }
}

extension HostConnection {
  public func attachment(sessionID: String, id: String, path: String) async throws -> Data {
    var buffer = AttachmentBuffer()
    while true {
      try Task.checkCancellation()
      let result = try await call(
        method: "x-relativity/session.attachment",
        params: .object([
          "sessionId": .string(sessionID), "id": .string(id), "path": .string(path),
          "offset": .number(Double(buffer.data.count)),
        ]))
      if try buffer.append(result) { return buffer.data }
    }
  }
}

public enum TranscriptImage {
  public static func decode(_ bytes: Data, maxPixels: Int) async throws -> CGImage {
    try Task.checkCancellation()
    guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
      let type = CGImageSourceGetType(source) as String?,
      [UTType.png, .jpeg, .gif, .webP].contains(where: { $0.identifier == type }),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0, width <= 64_000_000 / height
    else { throw AttachmentError.invalidImage }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixels,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw AttachmentError.invalidImage }
    return image
  }

  static func thumbnail(_ bytes: Data) async throws -> String {
    let image = try await decode(bytes, maxPixels: 1020)
    let data = NSMutableData()
    guard
      let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { throw AttachmentError.invalidImage }
    CGImageDestinationAddImage(output, image, nil)
    guard CGImageDestinationFinalize(output) else { throw AttachmentError.invalidImage }
    return "data:image/png;base64," + (data as Data).base64EncodedString()
  }
}
