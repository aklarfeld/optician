/// Menu bar tools come first in the panel. Keep the usual order within each group.
public struct ToolSelection: Equatable, Sendable {
    public enum Placement: String, Sendable {
        case menuBar, panelOnly, off
    }

    public let menuBar: [Provider]
    public let tracked: [Provider]

    public init(_ placement: (Provider) -> Placement = { _ in .menuBar }) {
        var visible: [Provider] = []
        var panelOnly: [Provider] = []
        for provider in Provider.allCases {
            switch placement(provider) {
            case .menuBar: visible.append(provider)
            case .panelOnly: panelOnly.append(provider)
            case .off: break
            }
        }
        menuBar = visible
        tracked = visible + panelOnly
    }

    public func ordered<T>(_ sources: [T], by provider: (T) -> Provider) -> [T] {
        tracked.compactMap { tool in sources.first { provider($0) == tool } }
    }
}
