import DarwinFiles
import DarwinHost
import DynamicRuntime
import RuntimeFonts

/// The fonts contract (`Documentation/Contracts/Fonts.md` in AppRuntime):
/// AppRuntime's `HostFontFace` over Core Text (`CoreTextFontEngine`), with
/// the fonts in the bundle's `Fonts` folder registered for the process. No
/// capability: fonts are the system's.
public enum DarwinFonts: DarwinHost.HostModule {

    public static var contracts: [ContractDescriptor] {
        HostFontsModule.contracts
    }

    public static func register(in registrar: some ContractRegistrar) {
        // The bundle's fonts are found through `HostFiles`, whether or not
        // the app uses `Files` itself.
        DarwinFiles.configureIfNeeded()
        if HostFontFace.engine == nil {
            HostFontFace.engine = CoreTextFontEngine()
        }
        HostFontsModule.register(in: registrar)
    }
}
