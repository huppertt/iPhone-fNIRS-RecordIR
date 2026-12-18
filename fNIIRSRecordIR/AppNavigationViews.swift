import SwiftUI

struct AppHeader: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform.path.ecg").font(.title).foregroundStyle(.cyan)
            VStack(alignment: .leading, spacing: 1) {
                Text("fNIIRS RecordIR").font(.title3.bold())
            }
            Spacer(minLength: 4)
        }
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

struct ReviewNavigationActions {
    let home: () -> Void
    let trends: () -> Void
    let collect: () -> Void
    let profile: (() -> Void)?
}

struct ReviewBottomNavigation: View {
    let actions: ReviewNavigationActions

    var body: some View {
        HStack(spacing: 0) {
            item("Home", symbol: "house", action: actions.home)
            item("Trends", symbol: "chart.bar", selected: true, action: actions.trends)
            item("Collect Brain Data", symbol: "brain.head.profile", action: actions.collect)
            item("Profile", symbol: "person.crop.circle", action: actions.profile)
        }
        .padding(.top, 12).padding(.bottom, 8)
        .background(Color(red: 0.015, green: 0.035, blue: 0.065))
        .overlay(alignment: .top) { Rectangle().fill(.cyan.opacity(0.25)).frame(height: 1) }
    }

    private func item(
        _ title: String, symbol: String, selected: Bool = false, action: (() -> Void)?
    ) -> some View {
        Button { action?() } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title2)
                Text(title).font(.system(size: 10, weight: .medium))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(selected ? .cyan : .white.opacity(0.7))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .opacity(action == nil ? 0.4 : 1)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SummaryBottomNavigation: View {
    let home: () -> Void
    let trends: () -> Void
    let live: () -> Void
    let sessions: () -> Void
    let profile: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            item("Home", symbol: "house", action: home)
            item("Trends", symbol: "chart.bar", action: trends)
            item("Live View", symbol: "brain.head.profile", action: live)
            item("Sessions", symbol: "calendar", action: sessions)
            item("Profile", symbol: "person.crop.circle", action: profile)
        }
        .padding(.top, 12).padding(.bottom, 8)
        .background(Color(red: 0.015, green: 0.035, blue: 0.065))
        .overlay(alignment: .top) { Rectangle().fill(.cyan.opacity(0.25)).frame(height: 1) }
    }

    private func item(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title2)
                Text(title).font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.7))
            .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.plain)
    }
}
