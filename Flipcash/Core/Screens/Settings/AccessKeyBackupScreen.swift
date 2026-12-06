//
//  AccessKeyBackupScreen.swift
//  Code
//
//  Created by Dima Bart on 2025-05-30.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

struct AccessKeyBackupScreen: View {

    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup

    @State private var buttonState: ButtonState = .normal
    @State private var dialogItem: DialogItem?
    
    private let mnemonic: MnemonicPhrase
    
    // MARK: - Init -
    
    init(mnemonic: MnemonicPhrase) {
        self.mnemonic = mnemonic
    }
    
    // MARK: - Body -
    
    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                
                Text("Your Access Key is the only way to access your account. Please keep it private and safe.")
                    .font(.appTextSmall)
                    .foregroundStyle(.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                
                Spacer()
                
                AccessKey(
                    mnemonic: mnemonic,
                    url: .login(with: mnemonic)
                )
                .contextMenu {
                    Button(action: copy) {
                        Label("Copy", systemImage: SystemSymbol.doc.rawValue)
                    }
                }
                
                Spacer()
                
                Button(action: saveToPhotosAction) {
                    ButtonStateLabel("Save to Photos", state: buttonState)
                }
                .buttonStyle(.filled)
                .disabled(!buttonState.isNormal)
            }
            .ignoresSafeArea(.keyboard)
            .foregroundStyle(.textMain)
            .padding([.horizontal, .top], 20)
            .bottomEdgePadding()
            .navigationTitle("Access Key")
            .toolbarTitleDisplayMode(.inline)
        }
        .dialog(item: $dialogItem)
    }
    
    // MARK: - Actions -
    
    private func saveToPhotosAction() {
        Task {
            buttonState = .loading
            
            do {
                try await PhotoLibrary.saveSecretRecoveryPhraseSnapshot(for: mnemonic)
                accessKeyBackup.recordBackup(method: .settings)

                try await Task.delay(milliseconds: 150)
                buttonState = .success
                
            } catch {
                buttonState = .normal
                dialogItem = .error(
                    title: "Failed to Save",
                    subtitle: "Please allow Flipcash access to Photos in Settings in order to save your Access Key."
                ) {
                    .destructive("Open Settings") {
                        URL.openSettings()
                    };
                    .notNow()
                }
            }
        }
    }
    
    // MARK: - Copy / Paste -
    
    private func copy() {
        UIPasteboard.general.string = mnemonic.phrase
    }
}
