import SwiftUI

struct SignInView: View {
    @Environment(AppStore.self) private var store
    @State private var showTokenMode = false
    @State private var manualToken = ""

    var body: some View {
        @Bindable var store = store
        ZStack {
            Color(red: 0.047, green: 0.051, blue: 0.067).ignoresSafeArea()

            VStack(spacing: 22) {
                Spacer()

                VStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.39, green: 0.40, blue: 0.95), Color(red: 0.22, green: 0.74, blue: 0.97)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 56, height: 56)
                        .overlay(Text("A").font(.title.bold()).foregroundStyle(.white))

                    Text("Awen")
                        .font(.largeTitle.bold())
                        .foregroundStyle(.white)
                    Text("Real-time team chat, AI agents, and live audio Jams.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    TextField("Server URL", text: $store.serverURLString)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                        .padding(12)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

                    if let err = store.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if !showTokenMode {
                        Button {
                            Task { await store.startOIDCSignIn() }
                        } label: {
                            HStack {
                                if store.isBusy { ProgressView().tint(.white) }
                                Text(store.isBusy ? "Signing in..." : "Sign in with VisiOffice")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.39, green: 0.40, blue: 0.95))
                        .disabled(store.isBusy)
                    } else {
                        SecureField("Bearer Token (awen_tok_... / awen_dev_...)", text: $manualToken)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .padding(12)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

                        Button {
                            Task { await store.signInWithToken(token: manualToken) }
                        } label: {
                            Text("Connect with Token")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isBusy || manualToken.isEmpty)
                    }

                    Button(showTokenMode ? "Use VisiOffice OIDC Sign-In" : "Self-hosted? Connect with Bearer Token") {
                        showTokenMode.toggle()
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                }
                .padding(20)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 20)

                Spacer()
            }
        }
    }
}
