import DynamicFiles
import DynamicFonts
import DynamicRuntime
import Foundation
import RuntimeHost
import Testing
@testable import DarwinFonts
@testable import RuntimeFonts

/// Records what a module registers.
final class RecordingRegistrar: ContractRegistrar {

    var registered: [String] = []

    func register(_ descriptor: ContractDescriptor, statics: StaticMethodTable?) {
        registered.append(descriptor.name)
    }
}

/// A face as `Typeface` reads one, over `HostFontFace` directly: this
/// package builds AppRuntime without `GuestExports`, so nothing crosses the
/// runtime here.
final class Face {

    let host: HostFontFace

    let size: Float

    var identifier: Int32 { host.identifier() }

    init(_ host: HostFontFace, size: Float) {
        self.host = host
        self.size = size
    }

    static func named(_ name: String, size: Float, scale: Float = 1) -> Face? {
        HostFontFace.make(name: name, size: size, scale: scale, weight: 400, design: 0).map { Face($0, size: size) }
    }

    static func system(size: Float, weight: Typeface.Weight = .regular, design: Typeface.Design = .default,
                       scale: Float = 1) -> Face? {
        HostFontFace.make(name: nil, size: size, scale: scale, weight: weight.rawValue, design: design.rawValue)
            .map { Face($0, size: size) }
    }

    static var registeredNames: [String] {
        HostFontFace.registeredNames().split(separator: "\n").map(String.init)
    }

    var metrics: FontMetrics { (try? FontRecords.decodeMetrics(host.metrics()))! }

    func glyphs(for characters: String) -> [Glyph] { (try? FontRecords.decodeGlyphs(host.glyphs(characters))) ?? [] }

    func shape(_ line: String, features: String = "") -> [ShapedGlyph] {
        (try? FontRecords.decodeShaped(host.shape(line, features: features))) ?? []
    }

    func face(of glyph: ShapedGlyph) -> Face {
        guard glyph.face != identifier, let fallback = host.fallback(glyph.face) as? HostFontFace else { return self }
        return Face(fallback, size: size)
    }

    func rasterize(_ glyphs: [Glyph]) -> [GlyphImage] {
        (try? FontRecords.decodeImages(host.rasterize(FontRecords.encode(glyphs)))) ?? []
    }

    func outline(_ glyph: Glyph) -> GlyphOutline? {
        let bytes = host.outline(Int32(bitPattern: glyph.index))
        return bytes.isEmpty ? nil : try? FontRecords.decodeOutline(bytes)
    }
}

/// Core Text, through `HostFontFace`.
///
/// `Fixtures/Inter-Regular-Shaping.ttf` is Inter (SIL Open Font License,
/// `Inter-OFL.txt`) at regular weight: printable ASCII with its OpenType
/// layout tables.
@Suite(.serialized) struct DarwinFontsTests {

    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.path

    /// A bundle whose `Fonts` folder holds Inter, registered as at launch.
    nonisolated(unsafe) static let registered: Bool = {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("fonts-\(UUID().uuidString)").path
        let fonts = bundle + "/Fonts"
        try! FileManager.default.createDirectory(atPath: fonts, withIntermediateDirectories: true)
        try! FileManager.default.copyItem(atPath: fixtures + "/Inter-Regular-Shaping.ttf", toPath: fonts + "/Inter-Regular.ttf")
        try! FileManager.default.copyItem(atPath: fixtures + "/Inter-OFL.txt", toPath: fonts + "/Inter-OFL.txt")
        try! HostFiles.configure(HostFiles.Configuration(directories: [.bundle: bundle]))
        HostFontFace.engine = CoreTextFontEngine()
        HostFontsModule.registerBundleFonts()
        return true
    }()

    func inter(size: Float = 32, scale: Float = 1) throws -> Face {
        #expect(Self.registered)
        return try #require(Face.named("Inter", size: size, scale: scale))
    }

    @Test func registersTheBundlesFonts() {
        #expect(Self.registered)
        #expect(Face.registeredNames == ["Inter-Regular"])
        let registrar = RecordingRegistrar()
        DarwinFonts.register(in: registrar)
        #expect(registrar.registered == ["org.pureswift.fonts.Face"])
        #expect(DarwinFonts.contracts.map(\.name) == registrar.registered)
        // Once a run.
        #expect(Face.registeredNames == ["Inter-Regular"])
    }

    @Test func opensByNameOnly() throws {
        for name in ["Inter", "Inter-Regular", "Inter Regular"] {
            #expect(try { () throws -> Face? in _ = try inter(); return Face.named(name, size: 12) }() != nil)
        }
        #expect(Face.named("No Such Font 9a7b", size: 12) == nil)
        #expect(Face.named("", size: 12) == nil)
        #expect(Face.named("Inter", size: 4096, scale: 2) == nil)
        #expect(Face.named("Inter", size: 0) == nil)
    }

    @Test func opensTheSystemFont() throws {
        for design in [Typeface.Design.default, .serif, .rounded, .monospaced] {
            let face = try #require(Face.system(size: 17, weight: .bold, design: design, scale: 2))
            #expect(face.metrics.ascent > 10)
            #expect(face.glyphs(for: "A") != [Glyph(0)])
        }
    }

    @Test func measuresInPoints() throws {
        let metrics = try inter(size: 32).metrics
        // Inter: ascent 0.97 em, descent 0.24, cap height 0.727, x height 0.545.
        #expect(abs(metrics.ascent - 31) < 1)
        #expect(abs(metrics.descent - 7.75) < 1)
        #expect(metrics.lineGap >= 0)
        #expect(abs(metrics.capHeight - 23.3) < 1)
        #expect(abs(metrics.xHeight - 17.4) < 1)
        #expect(metrics.unitsPerEm == 2048)
        #expect(try inter(size: 32, scale: 2).metrics == metrics)
    }

    @Test func mapsCharactersWithoutShaping() throws {
        let glyphs = try inter().glyphs(for: "Ab é")
        #expect(glyphs.count == 4)
        #expect(glyphs[0] != Glyph(0) && glyphs[1] != Glyph(0) && glyphs[2] != Glyph(0))
        #expect(glyphs[3] == Glyph(0))
    }

    @Test func shapesWithKerningAndContextualAlternates() throws {
        let face = try inter()
        let kerned = face.shape("AV")
        let unkerned = face.shape("AV", features: "-kern")
        #expect(kerned.count == 2 && unkerned.count == 2)
        #expect(kerned[0].advance < unkerned[0].advance)
        #expect(kerned.map(\.cluster) == [0, 1])
        #expect(kerned.allSatisfy { $0.face == face.identifier })
        // Inter's "->" becomes one arrow through calt.
        #expect(face.shape("->").count == 1)
        #expect(face.shape("->", features: "-calt").count == 2)
    }

    @Test func fallsBackForCharactersTheFaceLacks() throws {
        let face = try inter()
        let line = face.shape("Aé中")
        #expect(line.count == 3)
        #expect(line.map(\.cluster) == [0, 1, 3])
        #expect(line[0].face == face.identifier)
        let fallback = face.face(of: line[2])
        #expect(fallback !== face && line[2].glyph != Glyph(0))
        #expect(fallback.size == face.size)
        // The same number for the same fallback.
        #expect(face.shape("中").first?.face == line[2].face)
    }

    @Test func shapesRightToLeftInVisualOrder() throws {
        let face = try #require(Face.system(size: 20))
        let line = face.shape("שלום")
        #expect(line.count == 4)
        // The first character, ש, is drawn rightmost: last.
        #expect(line.map(\.cluster) == [6, 4, 2, 0])
    }

    @Test func rasterizesAtTheSizeTimesTheScale() throws {
        let glyph = try inter().glyphs(for: "H")[0]
        let one = try #require(try inter(size: 32, scale: 1).rasterize([glyph]).first)
        let two = try #require(try inter(size: 32, scale: 2).rasterize([glyph]).first)
        #expect(!one.isColor && one.pixels.count == one.width * one.height)
        #expect(abs(one.bearingY - 23) <= 2)
        #expect(abs(two.height - one.height * 2) <= 3)
        #expect(one.pixels.contains(255))
        let space = try inter().glyphs(for: " ")[0]
        #expect(try inter().rasterize([space]) == [.empty])
    }

    @Test func rasterizesColourGlyphs() throws {
        let face = try #require(Face.system(size: 20))
        let line = face.shape("😀")
        let emoji = try #require(line.first)
        let image = try #require(face.face(of: emoji).rasterize([emoji.glyph]).first)
        #expect(image.isColor && image.pixels.count == image.width * image.height * 4)
    }

    @Test func outlinesInPoints() throws {
        let face = try inter(size: 32)
        let outline = try #require(face.outline(face.glyphs(for: "O")[0]))
        guard case .move = outline.elements.first else {
            Issue.record("an outline starts with a move")
            return
        }
        #expect(outline.elements.contains(.close))
        let ys = outline.elements.compactMap { element -> Float? in
            switch element {
            case .line(let p), .quad(_, let p), .cubic(_, _, let p): p.y
            default: nil
            }
        }
        #expect((ys.max() ?? 0) > 20 && (ys.max() ?? 0) < 26)
        #expect(face.outline(face.glyphs(for: " ")[0]) == nil)
    }
}
