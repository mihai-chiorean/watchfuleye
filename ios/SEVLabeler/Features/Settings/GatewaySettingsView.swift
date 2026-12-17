internal import SwiftUI

struct GatewaySettingsView: View {
  let settings: GatewaySettings

  @Environment(\.dismiss) private var dismiss
  @State private var rawValue = ""
  @State private var validationMessage: String?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("https://gateway.example", text: $rawValue)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .textContentType(.URL)

          if let validationMessage {
            Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(AppPalette.danger)
          }
        } header: {
          Text("Private gateway")
        } footer: {
          Text(
            "Use the dashboard backend origin only. Local and tailnet HTTP addresses are accepted; public addresses must use HTTPS. Credentials and tokens are not stored in this field."
          )
        }

        if settings.endpoint != nil {
          Section {
            Button("Remove gateway", role: .destructive) {
              settings.clear()
              rawValue = ""
              validationMessage = nil
              dismiss()
            }
          }
        }
      }
      .navigationTitle("Gateway")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save() }
            .fontWeight(.semibold)
        }
      }
      .onAppear {
        rawValue = settings.endpoint?.baseURL.absoluteString ?? ""
      }
    }
    .presentationDetents([.medium, .large])
  }

  private func save() {
    do {
      try settings.save(rawValue)
      validationMessage = nil
      dismiss()
    } catch let error as GatewayConfigurationError {
      validationMessage = error.userMessage
    } catch {
      validationMessage = GatewayConfigurationError.invalidURL.userMessage
    }
  }
}
