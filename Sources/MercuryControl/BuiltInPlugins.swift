import AeroSpacePlugin
import MercuryPluginKit

/// The plugins compiled into this build, highest priority first. Leave one out by deleting it
/// here and its target dependency in Package.swift.
enum BuiltInPlugins {
    static let all: [any MercuryPlugin] = [AeroSpacePlugin()]
}
