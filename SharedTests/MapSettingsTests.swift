import Foundation
import Testing
@testable import Shared

struct MapSettingsTests {
    @Test func defaultsKeepTodaysLook() {
        let settings = SharedStore(defaults: temporaryDefaults()).mapSettings
        #expect(settings.appearance == .dark)
        #expect(settings.style == .muted)
        #expect(settings.colorScheme == .noaa)
        #expect(settings.radarOpacity == 0.75)
        #expect(settings.showsHighways)
        #expect(!settings.hidesLightReturns)
        #expect(settings.animationSpeed == .normal)
        #expect(!settings.smoothRadar)
        #expect(!settings.showsLegend)
        #expect(settings.minimalMapStrength == 0.4)
    }

    @Test func roundTrip() {
        let store = SharedStore(defaults: temporaryDefaults())
        var settings = MapSettings()
        settings.appearance = .light
        settings.style = .minimal
        settings.colorScheme = .weather
        settings.hidesLightReturns = true
        settings.radarOpacity = 0.4
        settings.animationSpeed = .fast
        settings.smoothRadar = true
        settings.showsHighways = false
        settings.showsLegend = true
        settings.minimalMapStrength = 0.65
        store.mapSettings = settings
        #expect(store.mapSettings == settings)
    }

    /// The first version stored the gray's opacity; map strength is its inverse.
    @Test func oldMinimalStrengthIsInverted() throws {
        let decoded = try JSONDecoder().decode(MapSettings.self, from: Data(#"{"minimalStrength":0.7}"#.utf8))
        #expect(abs(decoded.minimalMapStrength - 0.3) < 1e-9)
    }

    @Test func fullMapStrengthHasNoGray() {
        #expect(MapSettings.Style.minimalWash(dark: true, mapStrength: 1).alpha == 0)
        #expect(MapSettings.Style.minimalWash(dark: true, mapStrength: 0).alpha == 1)
    }

    @Test func missingKeysFallBackToDefaults() throws {
        let decoded = try JSONDecoder().decode(MapSettings.self, from: Data(#"{"style":"standard"}"#.utf8))
        var expected = MapSettings()
        expected.style = .standard
        #expect(decoded == expected)
    }
}
