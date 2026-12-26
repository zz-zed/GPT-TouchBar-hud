import CoreGraphics
import Foundation
import ImageIO

enum ArtworkRenderError: Error {
    case invalidImage
    case differentDimensions
    case unavailableColorSpace
    case renderFailed
    case differentPixels
}

func image(at path: String) throws -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = info[kCGImagePropertyPixelWidth] as? Int,
          let height = info[kCGImagePropertyPixelHeight] as? Int,
          (1...4096).contains(width), (1...4096).contains(height),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw ArtworkRenderError.invalidImage
    }
    return image
}

func render(_ image: CGImage, in space: CGColorSpace) throws -> Data {
    let rowBytes = image.width * 4
    var pixels = Data(count: rowBytes * image.height)
    try pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
        guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: rowBytes, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ArtworkRenderError.renderFailed
        }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return pixels
}

func compare(_ original: String, _ candidate: String) throws {
    let first = try image(at: original)
    let second = try image(at: candidate)
    guard first.width == second.width, first.height == second.height else {
        throw ArtworkRenderError.differentDimensions
    }
    for name in [CGColorSpace.displayP3, CGColorSpace.sRGB] {
        guard let space = CGColorSpace(name: name) else {
            throw ArtworkRenderError.unavailableColorSpace
        }
        guard try render(first, in: space) == render(second, in: space) else {
            throw ArtworkRenderError.differentPixels
        }
    }
}

do {
    guard CommandLine.arguments.count == 3 else { throw ArtworkRenderError.invalidImage }
    try compare(CommandLine.arguments[1], CommandLine.arguments[2])
    print("Original and candidate render identically in Display P3 and sRGB.")
} catch {
    FileHandle.standardError.write(Data("Artwork render comparison failed: \(error).\n".utf8))
    exit(1)
}
