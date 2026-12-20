#if os(macOS) || os(iOS)
  import CoreText
  import Foundation

  public enum ConversationFont {
    // Load the same file as WebKit without registering it globally or relying on installed fonts.
    private static let face: CGFont? = {
      guard
        let url = Bundle.module.url(
          forResource: "GoogleSansCode", withExtension: "ttf", subdirectory: "Transcript"),
        let provider = CGDataProvider(url: url as CFURL)
      else { return nil }
      return CGFont(provider)
    }()

    public static func composer(size: CGFloat) -> CTFont {
      guard let face else {
        assertionFailure("Bundled Google Sans Code font is unavailable.")
        return CTFontCreateWithName("Menlo" as CFString, size, nil)
      }
      let chinese = CTFontDescriptorCreateWithNameAndSize("PingFangSC-Regular" as CFString, size)
      let descriptor = CTFontDescriptorCreateWithAttributes(
        [kCTFontCascadeListAttribute: [chinese]] as CFDictionary)
      return CTFontCreateWithGraphicsFont(face, size, nil, descriptor)
    }
  }
#endif
