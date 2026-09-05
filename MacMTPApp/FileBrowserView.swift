import SwiftUI

struct FileBrowserView: View {
    @ObservedObject var session: FileBrowserSession

    var body: some View {
        content
            .background(Color(nsColor: .textBackgroundColor))
            .frame(minWidth: 480, minHeight: 360)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        Task { await session.navigateUp() }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(session.breadcrumbs.isEmpty)
                    .help("Go to the enclosing folder")
                }

                ToolbarSpacer(.flexible, placement: .primaryAction)

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await session.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(session.isLoading)
                    .help("Read this folder from the device again")
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let errorMessage = session.errorMessage {
            ContentUnavailableView(
                "Couldn't load this folder",
                systemImage: "exclamationmark.triangle",
                description: Text(errorMessage)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if session.isLoading {
            // A spinner rather than a placeholder headline: this is a state
            // that resolves in a moment, and a full empty-state panel that
            // flashes and disappears reads as an error.
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if session.items.isEmpty {
            ContentUnavailableView(
                "Empty Folder",
                systemImage: "folder",
                description: Text("There's nothing in this folder on the device.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            FileGridView(session: session) { item in
                Task {
                    if item.kind.isContainer {
                        await session.navigate(into: item)
                    } else {
                        await session.reveal(item)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if session.isLoadingMore {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.bottom, Metrics.windowInset)
                }
            }
        }
    }
}
