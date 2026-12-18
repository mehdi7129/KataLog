import Darwin
import Foundation

public enum SupportedPlatform {
    public static func supports(majorVersion: Int, nativeARM64: Bool) -> Bool {
        majorVersion == 27 && nativeARM64
    }

    public static func requireForLaunch() {
        #if arch(arm64)
        let nativeARM64 = true
        #else
        let nativeARM64 = false
        #endif
        if !supports(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                     nativeARM64: nativeARM64) {
            FileHandle.standardError.write(Data("KataLog requiert macOS 27.x sur Apple Silicon.\n".utf8))
            exit(EX_CONFIG)
        }
    }
}
