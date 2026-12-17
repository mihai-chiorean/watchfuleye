internal import SwiftUI

/// Backend address and token. The address is stored in `UserDefaults`; the
/// token is stored in the Keychain for that address only and is never shown
/// again after it is saved.
struct GatewaySettingsView: View {
  let settings: GatewaySettings

  @Environment(\.dismiss) private var dismiss
  @State private var rawValue = ""
  @State private var tokenValue = ""
  @State private var removesToken = false
  @State private var validationMessage: String?

  private var addressChanged: Bool {
    guard let current = settings.endpoint else { return true }
    guard let entered = try? GatewayEndpoint(rawValue) else { return true }
    return entered.baseURL != current.baseURL
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("http://10.0.0.20:8080", text: $rawValue)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .textContentType(.URL)
        } header: {
          Text("Backend address")
        } footer: {
          Text(
            "The dashboard backend's origin, without a path. Local and private-network HTTP addresses are accepted; public addresses must use HTTPS."
          )
        }

        Section {
          SecureField(tokenPlaceholder, text: $tokenValue)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textContentType(.password)
            .disabled(removesToken)

          if settings.hasAccessToken, !addressChanged {
            Toggle("Remove saved token", isOn: $removesToken)
          }
        } header: {
          Text("Token")
        } footer: {
          Text(tokenFooter)
        }

        if let validationMessage {
          Section {
            Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(AppPalette.danger)
          }
        }

        if settings.endpoint != nil {
          Section {
            Button("Remove backend", role: .destructive) {
              settings.clear()
              rawValue = ""
              tokenValue = ""
              validationMessage = nil
              dismiss()
            }
          }
        }
      }
      .navigationTitle("Backend")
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
        tokenValue = ""
        removesToken = false
      }
    }
    .presentationDetents([.medium, .large])
  }

  private var tokenPlaceholder: String {
    settings.hasAccessToken && !addressChanged ? "Saved · leave empty to keep" : "Optional"
  }

  private var tokenFooter: String {
    var text =
      "Needed when the backend runs with AUTH_MODE=token: the DASHBOARD_TOKEN value, 32 to 256 characters. It is kept in the Keychain on this phone and sent only to this address."
    if settings.hasAccessToken, addressChanged {
      text += " The saved token belongs to the previous address; enter it again to use it here."
    }
    return text
  }

  private func save() {
    let input: GatewayTokenInput
    if removesToken {
      input = .remove
    } else if tokenValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      input = .keepExisting
    } else {
      input = .replace(tokenValue)
    }
    do {
      try settings.save(rawValue, token: input)
      tokenValue = ""
      validationMessage = nil
      dismiss()
    } catch let error as GatewayConfigurationError {
      validationMessage = error.userMessage
    } catch let error as GatewayAccessTokenError {
      validationMessage = error.userMessage
    } catch {
      validationMessage = "The token could not be saved to the Keychain. Keep the phone unlocked and try again."
    }
  }
}
