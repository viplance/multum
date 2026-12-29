import MultumCore

/// Optional, provider-owned credential capture during an isolated browser sign-in.
/// The browser is discarded afterwards; synchronization uses the local provider.
public protocol WebSignInSessionCapturing: LocalClientProvider {
    var signInBootstrapJavaScript: String { get }
    var signInProbeJavaScript: String { get }
    var signInSnapshotJavaScript: String { get }
    var signInSnapshotKey: String { get }
}
