internal import SwiftUI

struct ObservationCaptureView: View {
  private enum TimePreset: String, CaseIterable, Identifiable {
    case now = "Now"
    case oneMinute = "1 min ago"
    case fiveMinutes = "5 min ago"
    case fifteenMinutes = "15 min ago"
    case custom = "Custom"

    var id: Self { self }
  }

  @Environment(\.dismiss) private var dismiss
  @State private var preset: TimePreset = .now
  @State private var customTime = Date()
  @State private var observedEvents: Set<ObservedEventType> = []
  @State private var before: MotorcycleState = .unknownState
  @State private var after: MotorcycleState = .unknownState
  @State private var notes = ""

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          HStack(alignment: .top, spacing: 12) {
            Image(systemName: "plus.viewfinder")
              .font(.title2)
              .foregroundStyle(AppPalette.signal)
            VStack(alignment: .leading, spacing: 4) {
              Text("Preview a missed event")
                .font(.headline)
                .foregroundStyle(AppPalette.ink)
              Text(
                "This fixture-only build does not save or submit this form. Observation persistence and clip pinning require a later gateway update."
              )
              .font(.caption)
              .foregroundStyle(AppPalette.muted)
            }
          }
          .padding(14)
          .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 16))

          VStack(alignment: .leading, spacing: 12) {
            Text("When did it happen?")
              .font(.headline)
              .foregroundStyle(AppPalette.ink)
            Picker("Time", selection: $preset) {
              ForEach(TimePreset.allCases) { value in
                Text(value.rawValue).tag(value)
              }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
            if preset == .custom {
              DatePicker(
                "Event time", selection: $customTime, displayedComponents: [.date, .hourAndMinute]
              )
              .datePickerStyle(.compact)
            }
          }

          VStack(alignment: .leading, spacing: 12) {
            Text("What did you observe?")
              .font(.headline)
              .foregroundStyle(AppPalette.ink)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: 8)], spacing: 8) {
              ForEach(ObservedEventType.allCases.filter { $0 != .cannotTell }, id: \.self) {
                eventType in
                Button {
                  if observedEvents.contains(eventType) {
                    observedEvents.remove(eventType)
                  } else {
                    observedEvents.insert(eventType)
                  }
                } label: {
                  Text(eventType.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(
                      observedEvents.contains(eventType) ? AppPalette.signal : AppPalette.ink
                    )
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                      observedEvents.contains(eventType)
                        ? AppPalette.signal.opacity(0.12) : AppPalette.surface,
                      in: RoundedRectangle(cornerRadius: 12)
                    )
                    .overlay {
                      RoundedRectangle(cornerRadius: 12)
                        .stroke(
                          observedEvents.contains(eventType) ? AppPalette.signal : AppPalette.line)
                    }
                }
                .buttonStyle(.plain)
              }
            }
          }

          HStack(spacing: 10) {
            stateMenu("Before", selection: $before)
            Image(systemName: "arrow.right").foregroundStyle(AppPalette.muted)
            stateMenu("After", selection: $after)
          }

          TextField("Optional notes", text: $notes, axis: .vertical)
            .lineLimit(2...5)
            .padding(12)
            .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(AppPalette.ink)

          Label(
            "Closing discards these entries; no missed event has been recorded",
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.footnote.weight(.semibold))
          .foregroundStyle(AppPalette.warning)
          .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(18)
      }
      .sevBackground()
      .navigationTitle("Missed-event preview")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(AppPalette.background, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Close") { dismiss() }
        }
      }
    }
    .tint(AppPalette.signal)
  }

  private func stateMenu(_ label: String, selection: Binding<MotorcycleState>) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label.uppercased())
        .font(.caption2.bold())
        .foregroundStyle(AppPalette.muted)
      Picker(label, selection: selection) {
        ForEach(MotorcycleState.allCases, id: \.self) { state in
          Text(state.displayName).tag(state)
        }
      }
      .pickerStyle(.menu)
      .tint(AppPalette.ink)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppPalette.raised, in: RoundedRectangle(cornerRadius: 12))
  }
}
