/// Keys of `VPModelSelection.options` (model.proto). Values come from the
/// model's published catalog; a missing key keeps the agent's own default.
public enum VPSelectionOption {
    /// One of `VPModelInfo.efforts`.
    public static let effort = "effort"
    /// An id from `VPModelInfo.serviceTiers`, or empty for the standard tier.
    public static let serviceTier = "service_tier"
}
