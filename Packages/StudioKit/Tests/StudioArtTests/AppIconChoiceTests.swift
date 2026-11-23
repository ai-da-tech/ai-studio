import StudioArt
import Testing

@Test func storedChoiceIsUsed() {
    #expect(AppIconChoice.resolve(HaloIcon.spark.rawValue) == .spark)
}

@Test func missingOrUnknownChoiceFallsBackToStandard() {
    #expect(AppIconChoice.resolve(nil) == .standard)
    #expect(AppIconChoice.resolve("nimb") == .standard)
}

@Test func smallIconsAreNotOffered() {
    #expect(!AppIconChoice.options.contains(.flat))
    #expect(!AppIconChoice.options.contains(.skyFlat))
    #expect(AppIconChoice.resolve(HaloIcon.skyFlat.rawValue) == .standard)
    #expect(AppIconChoice.options.first == .standard)
}
