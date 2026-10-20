#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Original vector artwork. Icon Composer supplies masking, glass, and shadows.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let icon = root.appendingPathComponent("Input Source Pro/Resources/InputFlow.icon")
let assets = icon.appendingPathComponent("Assets")
let menu = root.appendingPathComponent("Input Source Pro/Resources/Assets.xcassets/MenuBarIcon.imageset")
let previews = root.appendingPathComponent("dist/icon-preview")
for directory in [assets, menu, previews] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
}

func svg(_ body: String) -> String {
    """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
    \(body)
    </svg>
    """
}

let artwork: [String: String] = [
    "01-back-card.svg": svg("""
        <g transform="rotate(-8 393 433)">
          <rect x="186" y="226" width="414" height="414" rx="82" fill="white"/>
        </g>
        """),
    "02-letter-a.svg": svg("""
        <g transform="rotate(-8 393 433)">
          <path fill="#2049B8" fill-rule="evenodd" d="M292 527 L365 329 Q369 318 381 318 H405 Q417 318 421 329 L494 527 H445 L431 484 H355 L341 527 Z M368 444 H418 L393 367 Z"/>
        </g>
        """),
    "03-front-card.svg": svg("""
        <g transform="rotate(8 638 620)">
          <rect x="438" y="420" width="400" height="400" rx="82" fill="white"/>
        </g>
        """),
    "04-chinese-glyph.svg": svg("""
        <g transform="rotate(8 638 620)" fill="#253FB0">
          <path fill-rule="evenodd" d="M539 544 H737 V689 H539 Z M579 582 V651 H697 V582 Z"/>
          <path d="M617 501 H659 V734 H617 Z"/>
        </g>
        """),
    "05-flow.svg": svg("""
        <g fill="none" stroke="white" stroke-width="27" stroke-linecap="round" stroke-linejoin="round">
          <path d="M651 277 H754 M722 245 L754 277 L722 309"/>
          <path d="M376 747 H273 M305 715 L273 747 L305 779"/>
        </g>
        """),
]
for (name, contents) in artwork {
    try contents.write(to: assets.appendingPathComponent(name), atomically: true, encoding: .utf8)
}

func fill(_ color: String) -> [String: String] { ["solid": color] }
func layer(_ name: String, _ image: String, glass: Bool, colors: [String]? = nil) -> [String: Any] {
    var result: [String: Any] = ["name": name, "image-name": image, "glass": glass]
    if let colors {
        result["fill-specializations"] = [
            ["value": fill(colors[0])],
            ["appearance": "dark", "value": fill(colors[1])],
            ["appearance": "tinted", "value": fill(colors[2])],
        ]
    }
    return result
}

let cardColors = [
    "srgb:0.96078,0.98039,1.00000,1.00000",
    "srgb:0.71373,0.78824,0.96078,1.00000",
    "extended-gray:0.90000,1.00000",
]
let glyphColors = [
    "srgb:0.12549,0.24706,0.69020,1.00000",
    "srgb:0.09804,0.16078,0.40784,1.00000",
    "extended-gray:0.10000,1.00000",
]
func keycap(_ name: String, _ layers: [[String: Any]]) -> [String: Any] {
    [
        "name": name, "layers": layers, "lighting": "combined", "specular": true,
        "shadow": ["kind": "neutral", "opacity": 0.24],
        "translucency": ["enabled": true, "value": 0.1],
    ]
}
let document: [String: Any] = [
    "fill-specializations": [
        ["value": ["linear-gradient": [
            "srgb:0.09804,0.51765,0.96471,1.00000", "srgb:0.21176,0.18039,0.74510,1.00000",
        ]]],
        ["appearance": "dark", "value": ["linear-gradient": [
            "srgb:0.09020,0.23137,0.47059,1.00000", "srgb:0.10196,0.08627,0.27059,1.00000",
        ]]],
        ["appearance": "tinted", "value": "automatic"],
    ],
    "groups": [
        keycap("03 · Chinese input", [
            layer("Chinese input", "04-chinese-glyph.svg", glass: false, colors: glyphColors),
            layer("Front keycap", "03-front-card.svg", glass: true, colors: cardColors),
        ]),
        keycap("02 · Alphabetic input", [
            layer("Alphabetic input", "02-letter-a.svg", glass: false, colors: glyphColors),
            layer("Rear keycap", "01-back-card.svg", glass: true, colors: cardColors),
        ]),
        [
            "name": "01 · Automatic flow",
            "layers": [layer("Opposing directions", "05-flow.svg", glass: true)],
            "lighting": "combined", "specular": true,
            "shadow": ["kind": "neutral", "opacity": 0.12],
            "translucency": ["enabled": true, "value": 0.3],
        ],
    ],
    "supported-platforms": ["squares": ["macOS"]],
]
let json = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
try json.write(to: icon.appendingPathComponent("icon.json"), options: .atomic)

func drawMenuMark(_ context: CGContext) {
    context.setStrokeColor(CGColor(gray: 0, alpha: 1))
    context.setLineWidth(1.65)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 2.3, y: 11))
    context.addLine(to: CGPoint(x: 13.2, y: 11))
    context.move(to: CGPoint(x: 10.4, y: 13.7))
    context.addLine(to: CGPoint(x: 13.2, y: 11))
    context.addLine(to: CGPoint(x: 10.4, y: 8.3))
    context.move(to: CGPoint(x: 13.7, y: 5))
    context.addLine(to: CGPoint(x: 2.8, y: 5))
    context.move(to: CGPoint(x: 5.6, y: 7.7))
    context.addLine(to: CGPoint(x: 2.8, y: 5))
    context.addLine(to: CGPoint(x: 5.6, y: 2.3))
    context.strokePath()
}
var page = CGRect(x: 0, y: 0, width: 16, height: 16)
let consumer = CGDataConsumer(url: menu.appendingPathComponent("menu.pdf") as CFURL)!
let pdf = CGContext(consumer: consumer, mediaBox: &page, nil)!
pdf.beginPDFPage(nil)
drawMenuMark(pdf)
pdf.endPDFPage()
pdf.closePDF()
let contents: [String: Any] = [
    "images": [["filename": "menu.pdf", "idiom": "mac"]],
    "info": ["author": "xcode", "version": 1],
    "properties": ["preserves-vector-representation": true, "template-rendering-intent": "template"],
]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: menu.appendingPathComponent("Contents.json"), options: .atomic)
let oldMenu = menu.appendingPathComponent("menu 1.pdf")
if FileManager.default.fileExists(atPath: oldMenu.path) { try FileManager.default.removeItem(at: oldMenu) }

let bitmap = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
bitmap.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
bitmap.scaleBy(x: 8, y: 8)
drawMenuMark(bitmap)
let destination = CGImageDestinationCreateWithURL(previews.appendingPathComponent("menu-mark.png") as CFURL,
                                                  UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, bitmap.makeImage()!, nil)
CGImageDestinationFinalize(destination)
print("Generated InputFlow.icon and original monochrome menu mark")
