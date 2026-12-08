#if os(macOS)
import WikiDaemonGRPCContract
import WikiFSEngine

public enum GRPCSessionUsage {
    public static func encode(_ usage: SessionUsage) -> AppDaemonSessionUsage {
        .with {
            $0.inputTokens = Int64(usage.inputTokens)
            $0.outputTokens = Int64(usage.outputTokens)
            $0.totalTokens = Int64(usage.totalTokens)
            $0.contextUsed = Int64(usage.contextUsed)
            $0.contextSize = Int64(usage.contextSize)
            if let value = usage.cachedReadTokens { $0.cachedReadTokens = Int64(value) }
            if let value = usage.cachedWriteTokens { $0.cachedWriteTokens = Int64(value) }
            if let value = usage.thoughtTokens { $0.thoughtTokens = Int64(value) }
            if let value = usage.cost { $0.cost = value }
            if let value = usage.currency { $0.currency = value }
            if let value = usage.providerLabel { $0.providerLabel = value }
            if let value = usage.modelId { $0.modelID = value }
            if let value = usage.modelName { $0.modelName = value }
            if let value = usage.thinkingLevel { $0.thinkingLevel = value }
        }
    }

    public static func decode(_ wire: AppDaemonSessionUsage) -> SessionUsage {
        SessionUsage(
            inputTokens: Int(wire.inputTokens), outputTokens: Int(wire.outputTokens),
            totalTokens: Int(wire.totalTokens),
            cachedReadTokens: wire.hasCachedReadTokens ? Int(wire.cachedReadTokens) : nil,
            cachedWriteTokens: wire.hasCachedWriteTokens ? Int(wire.cachedWriteTokens) : nil,
            thoughtTokens: wire.hasThoughtTokens ? Int(wire.thoughtTokens) : nil,
            cost: wire.hasCost ? wire.cost : nil, currency: wire.hasCurrency ? wire.currency : nil,
            contextUsed: Int(wire.contextUsed), contextSize: Int(wire.contextSize),
            providerLabel: wire.hasProviderLabel ? wire.providerLabel : nil,
            modelId: wire.hasModelID ? wire.modelID : nil,
            modelName: wire.hasModelName ? wire.modelName : nil,
            thinkingLevel: wire.hasThinkingLevel ? wire.thinkingLevel : nil)
    }
}
#endif
