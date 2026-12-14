#!/usr/bin/swift
// Generate the iPhone app's icon (ios/Resources/Assets.xcassets/AppIcon,
// and the same picture as the Logo image the app shows) from the Mac
// app's. A macOS icon is a rounded plate inside a
// transparent margin; iOS wants a full-bleed, opaque square and rounds
// the corners itself. So the plate is found (its opaque bounds), cut
// out and scaled to fill the square, and its rim and rounded corners
// fade into the plate's own colour. Re-run after changing the base icon:
//
//   /usr/bin/swift scripts/make-ios-icon.swift
//
// (/usr/bin/swift, same as scripts/eval: the swiftly toolchain on this
// machine doesn't match the system SDK.)
import AppKit
import CoreImage

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
let source = root.appendingPathComponent("Sources/Pigeon/Assets.xcassets/AppIcon.appiconset/icon_512@2x.png")
let catalog = root.appendingPathComponent("ios/Resources/Assets.xcassets")
let iconSet = catalog.appendingPathComponent("AppIcon.appiconset")
let logoSet = catalog.appendingPathComponent("Logo.imageset")

guard let data = try? Data(contentsOf: source), let rep = NSBitmapImageRep(data: data) else {
    fatalError("cannot read \(source.path)")
}
let width = rep.pixelsWide, height = rep.pixelsHigh

// The plate: rows and columns that hold any mostly opaque pixel.
var minX = width, maxX = -1, minY = height, maxY = -1
for y in 0..<height {
    for x in 0..<width where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
        minX = min(minX, x); maxX = max(maxX, x)
        minY = min(minY, y); maxY = max(maxY, y)
    }
}
guard maxX > minX, maxY > minY else { fatalError("no opaque plate in the source icon") }

let side = 1024
let scale = CGFloat(side) / CGFloat(maxX - minX + 1)
// The plate's rounded corners (their soft, part-transparent rim) would
// show where iOS rounds the square differently, so only what's inside
// them is kept, faded over a soft band into the plate's colour there.
// The kept shape is rounded more than the plate (radius 184 of 1024 in
// the Mac icon) so that, blur included, it stays clear of the corners.
let edge = CGFloat(side) * 0.04, feather = CGFloat(side) * 0.01, radius = CGFloat(side) * 0.235

// The plate's colour along the band, averaged (source pixels).
let ring = Int(((edge + feather * 3) / scale).rounded())
var sum = (r: 0.0, g: 0.0, b: 0.0), count = 0.0
for t in stride(from: minX + ring, through: maxX - ring, by: 4) {
    for (x, y) in [(t, minY + ring), (t, maxY - ring), (minX + ring, t), (maxX - ring, t)] {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
        sum.r += c.redComponent; sum.g += c.greenComponent; sum.b += c.blueComponent; count += 1
    }
}
guard count > 0 else { fatalError("cannot sample the plate colour") }
let plate = CIColor(red: sum.r / count, green: sum.g / count, blue: sum.b / count)

let square = CGRect(x: 0, y: 0, width: side, height: side)
guard let cgSource = rep.cgImage,
      // (CGImage cropping counts y from the top, as colorAt does.)
      let cropped = cgSource.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)),
      let rounded = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
          "inputExtent": CIVector(cgRect: square.insetBy(dx: edge, dy: edge)),
          "inputRadius": radius, "inputColor": CIColor.white]),
      let shape = rounded.outputImage
else { fatalError("cannot set up the icon's layers") }
let artwork = CIImage(cgImage: cropped).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
let mask = shape.composited(over: CIImage(color: .black).cropped(to: square))
    .clampedToExtent().applyingGaussianBlur(sigma: feather).cropped(to: square)
let icon = artwork.applyingFilter("CIBlendWithMask", parameters: [
    kCIInputBackgroundImageKey: CIImage(color: plate).cropped(to: square),
    kCIInputMaskImageKey: mask,
]).cropped(to: square)

// Opaque (no alpha channel): iOS app icons may not be transparent.
guard let flattened = CIContext().createCGImage(icon, from: square),
      let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
else { fatalError("cannot create drawing context") }
context.draw(flattened, in: square)
guard let image = context.makeImage(),
      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
else { fatalError("cannot encode PNG") }
try FileManager.default.createDirectory(at: iconSet, withIntermediateDirectories: true)
try png.write(to: iconSet.appendingPathComponent("icon_1024.png"))
try Data("""
    {
      "images" : [
        { "filename" : "icon_1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }
      ],
      "info" : { "author" : "xcode", "version" : 1 }
    }

    """.utf8).write(to: iconSet.appendingPathComponent("Contents.json"))
try FileManager.default.createDirectory(at: logoSet, withIntermediateDirectories: true)
try png.write(to: logoSet.appendingPathComponent("logo.png"))
try Data("""
    {
      "images" : [
        { "filename" : "logo.png", "idiom" : "universal" }
      ],
      "info" : { "author" : "xcode", "version" : 1 }
    }

    """.utf8).write(to: logoSet.appendingPathComponent("Contents.json"))
try Data("""
    {
      "info" : { "author" : "xcode", "version" : 1 }
    }

    """.utf8).write(to: catalog.appendingPathComponent("Contents.json"))
print("plate \(minX)…\(maxX) × \(minY)…\(maxY), colour \(plate) → \(iconSet.path)")
