import SwiftUI

/// Standardized header for modal popups/sheets with a leading close (×) button
/// and consistent horizontal/vertical padding before the title.
struct PopupHeaderView: View {
    let title: String
    var onClose: () -> Void
    @State private var isHoveringClose = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                ZStack {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                        .frame(width: 14, height: 14)
                    Image(systemName: "xmark")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Color.black.opacity(isHoveringClose ? 0.65 : 0.0))
                }
                .contentShape(Rectangle().size(width: 22, height: 22))
            }
            .buttonStyle(.plain)
            .onHover { isHoveringClose = $0 }
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(L("Close"))

            Text(title)
                .font(.headline)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

extension View {
    /// Prepends the unified macOS popup header and divider above the view.
    func popupHeader(title: String, onClose: @escaping () -> Void) -> some View {
        #if os(macOS)
        VStack(spacing: 0) {
            PopupHeaderView(title: title, onClose: onClose)
            Divider()
            self
        }
        #else
        self
        #endif
    }
}
