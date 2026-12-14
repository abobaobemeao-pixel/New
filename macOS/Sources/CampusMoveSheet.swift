// "Move to…" sheet for files and folders in external courses and for your
// own files and folders in Moodle courses. Identical in the iOS and macOS targets.

import SwiftUI

struct CampusMoveTarget: Identifiable {
    /// An empty ID stands for the course's top level.
    let id: String
    let name: String
    let depth: Int
    let symbol: String
    var current = false
}

struct CampusMoveSheet: View {
    let itemName: String
    let footer: String
    let targets: [CampusMoveTarget]
    let choose: (CampusMoveTarget) -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if targets.isEmpty { Text("There is no other folder to move this to.").foregroundStyle(.secondary) }
                    ForEach(targets) { target in
                        Button { choose(target) } label: {
                            HStack {
                                Image(systemName: target.symbol).foregroundStyle(target.id.isEmpty ? Color.secondary : Color.orange)
                                Text(target.name).foregroundStyle(target.current ? Color.secondary : Color.primary).lineLimit(2)
                                Spacer()
                                if target.current { Text("Current").font(.caption).foregroundStyle(.secondary) }
                            }
                            .padding(.leading, CGFloat(min(target.depth, 8)) * 16)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(target.current)
                    }
                } footer: { Text(footer) }
            }
            .navigationTitle("Move \u{201C}" + itemName + "\u{201D}")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}
