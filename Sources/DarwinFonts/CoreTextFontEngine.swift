import CoreGraphics
import CoreText
import DynamicFonts
import Foundation
import RuntimeFonts
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// The fonts contract's engine on Apple platforms: Core Text.
///
/// Names are matched as Core Text matches them, PostScript names first,
/// then family names, and a name it doesn't have is nil rather than
/// Helvetica. Shaping is a `CTLine`, so fallback, bidirectional text and
/// OpenType features are Core Text's. Glyphs are drawn without font
/// smoothing, as coverage.
public final class CoreTextFontEngine: FontEngine {

    /// Fallback faces, by PostScript name, size and scale, so shaping
    /// answers with the same face each time.
    private var fallbacks: [String: CoreTextFace] = [:]

    public init() { }

    public func makeFace(name: String?, size: Float, scale: Float, weight: Typeface.Weight, design: Typeface.Design)
        -> (any EngineFace)? {
        let font: CTFont
        if let name {
            guard let named = CoreTextFontEngine.font(named: name, size: CGFloat(size)) else { return nil }
            font = named
        } else {
            font = CoreTextFontEngine.systemFont(size: CGFloat(size), weight: weight, design: design)
        }
        return CoreTextFace(font: font, scale: scale, engine: self)
    }

    public func register(fontFiles paths: [String]) -> [String] {
        var names: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path) as CFURL
            guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url) as? [CTFontDescriptor],
                  !descriptors.isEmpty else { continue }
            // Already registered is fine: the names are what's wanted.
            CTFontManagerRegisterFontsForURL(url, .process, nil)
            for descriptor in descriptors {
                if let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String {
                    names.append(name)
                }
            }
        }
        return names
    }

    func fallback(_ font: CTFont, scale: Float) -> CoreTextFace {
        let key = "\(CTFontCopyPostScriptName(font) as String)@\(CTFontGetSize(font))@\(scale)"
        if let known = fallbacks[key] {
            return known
        }
        let face = CoreTextFace(font: font, scale: scale, engine: self)
        fallbacks[key] = face
        return face
    }

    // MARK: Finding fonts

    /// Lower case, without spaces, hyphens or underscores: how a name is
    /// compared.
    static func normalized(_ name: String) -> String {
        String(name.lowercased().filter { $0 != " " && $0 != "-" && $0 != "_" })
    }

    /// The font by PostScript, full or family name, or nil: Core Text
    /// answers a name it doesn't have with another font, which is refused.
    static func font(named name: String, size: CGFloat) -> CTFont? {
        let wanted = normalized(name)
        let byName = CTFontCreateWithName(name as CFString, size, nil)
        if names(of: byName).contains(wanted) {
            return byName
        }
        let attributes = [kCTFontFamilyNameAttribute: name] as CFDictionary
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes)
        let byFamily = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        if normalized(CTFontCopyFamilyName(byFamily) as String) == wanted {
            return byFamily
        }
        return nil
    }

    static func names(of font: CTFont) -> Set<String> {
        var names: Set<String> = [normalized(CTFontCopyPostScriptName(font) as String)]
        names.insert(normalized(CTFontCopyFullName(font) as String))
        names.insert(normalized(CTFontCopyFamilyName(font) as String))
        return names
    }

    static func systemFont(size: CGFloat, weight: Typeface.Weight, design: Typeface.Design) -> CTFont {
        #if canImport(AppKit)
        var font = NSFont.systemFont(ofSize: size, weight: platformWeight(weight))
        if let systemDesign = platformDesign(design),
           let descriptor = font.fontDescriptor.withDesign(systemDesign),
           let designed = NSFont(descriptor: descriptor, size: size) {
            font = designed
        }
        return font as CTFont
        #elseif canImport(UIKit)
        var font = UIFont.systemFont(ofSize: size, weight: platformWeight(weight))
        if let systemDesign = platformDesign(design),
           let descriptor = font.fontDescriptor.withDesign(systemDesign) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return font as CTFont
        #else
        return CTFontCreateUIFontForLanguage(.system, size, nil)!
        #endif
    }

    #if canImport(AppKit)
    typealias PlatformWeight = NSFont.Weight
    typealias PlatformDesign = NSFontDescriptor.SystemDesign
    #elseif canImport(UIKit)
    typealias PlatformWeight = UIFont.Weight
    typealias PlatformDesign = UIFontDescriptor.SystemDesign
    #endif

    #if canImport(AppKit) || canImport(UIKit)
    static func platformWeight(_ weight: Typeface.Weight) -> PlatformWeight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        }
    }

    static func platformDesign(_ design: Typeface.Design) -> PlatformDesign? {
        switch design {
        case .default: nil
        case .serif: .serif
        case .rounded: .rounded
        case .monospaced: .monospaced
        }
    }
    #endif
}

/// A Core Text font at a size, with the scale its images are drawn at.
final class CoreTextFace: EngineFace {

    let font: CTFont

    let scale: Float

    unowned let engine: CoreTextFontEngine

    let postScriptName: String

    init(font: CTFont, scale: Float, engine: CoreTextFontEngine) {
        self.font = font
        self.scale = scale
        self.engine = engine
        self.postScriptName = CTFontCopyPostScriptName(font) as String
    }

    var metrics: FontMetrics {
        FontMetrics(
            ascent: Float(CTFontGetAscent(font)),
            descent: Float(CTFontGetDescent(font)),
            lineGap: Float(CTFontGetLeading(font)),
            capHeight: Float(CTFontGetCapHeight(font)),
            xHeight: Float(CTFontGetXHeight(font)),
            unitsPerEm: Float(CTFontGetUnitsPerEm(font)))
    }

    func glyphs(for characters: String) -> [UInt32] {
        characters.unicodeScalars.map { scalar in
            var units = Array(String(scalar).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            guard CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) else { return 0 }
            return UInt32(glyphs[0])
        }
    }

    // MARK: Shaping

    func shape(_ line: String, features: [String]) -> [EngineShapedGlyph] {
        let shapingFont = features.isEmpty ? font : withFeatures(features)
        var settings: [CFString: Any] = [kCTFontAttributeName: shapingFont]
        // Core Text kerns whatever the font's `kern` feature says; a kern
        // of 0 is how it's turned off.
        if features.contains(where: { $0 == "-kern" || $0 == "kern=0" }) {
            settings[kCTKernAttributeName] = 0 as CFNumber
        }
        let attributes = settings as CFDictionary
        guard let string = CFAttributedStringCreate(nil, line as CFString, attributes) else { return [] }
        let ctLine = CTLineCreateWithAttributedString(string)
        let utf8Offsets = CoreTextFace.utf8Offsets(of: line)

        struct Placed {
            var glyph: CGGlyph
            var x: CGFloat
            var y: CGFloat
            var advance: CGFloat
            var cluster: Int
            var face: CoreTextFace?
        }

        // Each run's glyphs in visual order, and the runs by where they start.
        var runs: [[Placed]] = []
        for run in CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
            CTRunGetAdvances(run, CFRange(location: 0, length: 0), &advances)
            CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)

            let runAttributes = CTRunGetAttributes(run) as NSDictionary
            var face: CoreTextFace?
            if let value = runAttributes[kCTFontAttributeName as String] {
                let runFont = value as! CTFont
                if CTFontCopyPostScriptName(runFont) as String != postScriptName {
                    face = engine.fallback(runFont, scale: scale)
                }
            }

            var placed: [Placed] = []
            placed.reserveCapacity(count)
            for index in 0 ..< count {
                let utf16 = min(max(indices[index], 0), utf8Offsets.count - 1)
                placed.append(Placed(glyph: glyphs[index], x: positions[index].x, y: positions[index].y,
                                     advance: advances[index].width, cluster: utf8Offsets[utf16], face: face))
            }
            if count > 1, placed[0].x > placed[count - 1].x {
                placed.reverse()
            }
            runs.append(placed)
        }
        runs.sort { $0[0].x < $1[0].x }

        // Advances move the pen; offsets carry where Core Text put each
        // glyph, so drawing at pen plus offset lands on its position.
        var shaped: [EngineShapedGlyph] = []
        var pen: CGFloat = 0
        for placed in runs.joined() {
            shaped.append(EngineShapedGlyph(glyph: UInt32(placed.glyph), face: placed.face,
                                            advance: Float(placed.advance), offsetX: Float(placed.x - pen),
                                            offsetY: Float(placed.y), cluster: placed.cluster))
            pen += placed.advance
        }
        return shaped
    }

    /// The UTF-8 offset at each UTF-16 offset of the string, and one past
    /// the end.
    static func utf8Offsets(of string: String) -> [Int] {
        var offsets: [Int] = []
        offsets.reserveCapacity(string.utf16.count + 1)
        var utf8 = 0
        for scalar in string.unicodeScalars {
            for _ in 0 ..< UTF16.width(scalar) {
                offsets.append(utf8)
            }
            utf8 += UTF8.width(scalar)
        }
        offsets.append(utf8)
        return offsets
    }

    /// The font with OpenType features set: `liga`, `-liga`, `+ss01`,
    /// `ss01=2`.
    func withFeatures(_ features: [String]) -> CTFont {
        var settings: [[CFString: Any]] = []
        for feature in features {
            var tag = Substring(feature)
            var value = 1
            if tag.hasPrefix("-") {
                tag = tag.dropFirst()
                value = 0
            } else if tag.hasPrefix("+") {
                tag = tag.dropFirst()
            }
            if let equals = tag.firstIndex(of: "=") {
                value = Int(tag[tag.index(after: equals)...]) ?? 1
                tag = tag[..<equals]
            }
            guard tag.count == 4 else { continue }
            settings.append([kCTFontOpenTypeFeatureTag: String(tag), kCTFontOpenTypeFeatureValue: value])
        }
        guard !settings.isEmpty else { return font }
        let attributes = [kCTFontFeatureSettingsAttribute: settings] as CFDictionary
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes)
        return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
    }

    // MARK: Images and outlines

    var hasColorGlyphs: Bool {
        CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
    }

    func rasterize(_ glyph: UInt32) -> GlyphImage {
        guard glyph <= UInt32(UInt16.max) else { return .empty }
        var cgGlyph = CGGlyph(glyph)
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &cgGlyph, &bounds, 1)
        guard bounds.width > 0, bounds.height > 0 else { return .empty }

        // A pixel of room on each side, for antialiasing.
        let pixels = CGFloat(scale)
        let minX = (bounds.minX * pixels).rounded(.down) - 1
        let minY = (bounds.minY * pixels).rounded(.down) - 1
        let maxX = (bounds.maxX * pixels).rounded(.up) + 1
        let maxY = (bounds.maxY * pixels).rounded(.up) + 1
        let width = Int(maxX - minX)
        let height = Int(maxY - minY)
        guard width > 0, height > 0, width <= FontRecords.maximumImageSide, height <= FontRecords.maximumImageSide else {
            return .empty
        }

        let isColor = hasColorGlyphs
        let bytesPerPixel = isColor ? 4 : 1
        let context: CGContext?
        if isColor {
            context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        } else {
            context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)
        }
        guard let context else { return .empty }
        if !isColor {
            // White on black: the gray level is the coverage.
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(gray: 1, alpha: 1)
        }
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.translateBy(x: -minX, y: -minY)
        context.scaleBy(x: pixels, y: pixels)
        var origin = CGPoint.zero
        CTFontDrawGlyphs(font, &cgGlyph, &origin, 1, context)

        guard let data = context.data else { return .empty }
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
                                              count: width * height * bytesPerPixel))
        return GlyphImage(width: width, height: height, bearingX: Int(minX), bearingY: Int(maxY),
                          isColor: isColor, pixels: bytes)
    }

    func outline(_ glyph: UInt32) -> GlyphOutline? {
        guard glyph <= UInt32(UInt16.max), let path = CTFontCreatePathForGlyph(font, CGGlyph(glyph), nil) else {
            return nil
        }
        var elements: [GlyphOutline.Element] = []
        func point(_ point: CGPoint) -> GlyphOutline.Point {
            GlyphOutline.Point(Float(point.x), Float(point.y))
        }
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint:
                elements.append(.move(point(element.points[0])))
            case .addLineToPoint:
                elements.append(.line(point(element.points[0])))
            case .addQuadCurveToPoint:
                elements.append(.quad(control: point(element.points[0]), to: point(element.points[1])))
            case .addCurveToPoint:
                elements.append(.cubic(control1: point(element.points[0]), control2: point(element.points[1]),
                                       to: point(element.points[2])))
            case .closeSubpath:
                elements.append(.close)
            @unknown default:
                break
            }
        }
        return elements.isEmpty ? nil : GlyphOutline(elements)
    }
}
