import BankingKit
import SwiftUI

struct LoginView: View {
    @Environment(AppSession.self) private var session
    @State private var isNew = false
    @State private var email = ""
    @State private var password = ""
    @State private var isSending = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Email", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("email")
                    SecureField("Password", text: $password)
                        .textContentType(isNew ? .newPassword : .password)
                        .onSubmit(submit)
                        .accessibilityIdentifier("password")
                } footer: {
                    if let message = problem ?? session.notice {
                        Text(message).foregroundStyle(.red)
                    } else if isNew {
                        Text("Use at least 8 characters.")
                    }
                }
                Section {
                    Button(action: submit) {
                        HStack {
                            Text(isNew ? "Create user" : "Sign in")
                            if isSending { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("submit")
                    Button(isNew ? "I already have a login" : "Create a new user") {
                        isNew.toggle()
                        problem = nil
                    }
                    .disabled(isSending)
                }
            }
            .navigationTitle(isNew ? "Register" : "Sign in")
        }
    }

    private var canSubmit: Bool {
        !isSending && !email.isEmpty && password.count >= (isNew ? 8 : 1)
    }

    private func submit() {
        guard canSubmit else { return }
        isSending = true
        problem = nil
        Task {
            defer { isSending = false }
            do {
                try await session.signIn(email: email, password: password, isNew: isNew)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
