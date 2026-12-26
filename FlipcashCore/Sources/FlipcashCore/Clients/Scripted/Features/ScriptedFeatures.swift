#if DEBUG
/// The features available to a scripted app launch.
enum ScriptedFeatures {
    /// Each session selects one feature by id or uses the base alone.
    static var all: [any ScriptedFeature] { [ChatSendRetryFeature(), RequestPayFeature()] + WithdrawFeature.ids.sorted().map(WithdrawFeature.init) }
}
#endif
