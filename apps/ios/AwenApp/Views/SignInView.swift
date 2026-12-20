import SwiftUI

struct SignInView: View {
    @Environment(AppStore.self) private var store
    @State private var showTokenMode = false
    @State private var manualToken = ""

    var body: some View {
        @Bindable var store = store
        ZStack {
            AwenTheme.bgMain.ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                VStack(spacing: 12) {
                    AwenLogoView(size: 64, showTile: true, animated: store.isBusy)

                    Text("Awen")
                        .font(.largeTitle.bold())
                        .foregroundStyle(AwenTheme.textPrimary)
                    Text("Real-time team chat, AI agents, and live Syncs.")
                        .font(.subheadline)
                        .foregroundStyle(AwenTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    TextField("Server URL", text: $store.serverURLString)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                        .foregroundStyle(AwenTheme.textPrimary)
                        .padding(12)
                        .background(AwenTheme.bgComposer, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(AwenTheme.border, lineWidth: 1)
                        )

                    if let err = store.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(AwenTheme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if !showTokenMode {
                        Button {
                            Task { await store.startOIDCSignIn() }
                        } label: {
                            HStack(spacing: 8) {
                                if store.isBusy { ProgressView().tint(.white) }
                                Text(store.isBusy ? "Signing in..." : "Sign in with VisiOffice")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AwenTheme.accent)
                        .disabled(store.isBusy)
                    } else {
                        SecureField("Bearer Token (awen_tok_... / awen_dev_...)", text: $manualToken)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .foregroundStyle(AwenTheme.textPrimary)
                            .padding(12)
                            .background(AwenTheme.bgComposer, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(AwenTheme.border, lineWidth: 1)
                            )

                        Button {
                            Task { await store.signInWithToken(token: manualToken) }
                        } label: {
                            Text("Connect with Token")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AwenTheme.accent)
                        .disabled(store.isBusy || manualToken.isEmpty)
                    }

                    Button(showTokenMode ? "Use VisiOffice OIDC Sign-In" : "Self-hosted? Connect with Bearer Token") {
                        showTokenMode.toggle()
                    }
                    .font(.footnote)
                    .foregroundStyle(AwenTheme.textSecondary)
                    .padding(.top, 4)
                }
                .padding(20)
                .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(AwenTheme.border, lineWidth: 1)
                )
                .padding(.horizontal, 20)

                Spacer()
            }
        }
    }
}
