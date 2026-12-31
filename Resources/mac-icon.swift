// mac-icon <square 1024 icon.png> <out.png>: the icon in the Mac's shape.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 3, let image = NSImage(contentsOfFile: arguments[1]) else { fatalError("mac-icon <in.png> <out.png>") }
let side = 1024.0, inset = 100.0
let context = CGContext(
  data: nil, width: Int(side), height: Int(side), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
let shape = NSRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
NSBezierPath(roundedRect: shape, xRadius: 185, yRadius: 185).addClip()
image.draw(in: shape, from: .zero, operation: .copy, fraction: 1)
try NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
  .write(to: URL(fileURLWithPath: arguments[2]))
