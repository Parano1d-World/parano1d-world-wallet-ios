import SwiftUI

struct AppCodeEntry:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    let kind:AppCodeKind
    @Binding var value:String
    /// Smaller keys on the terminal lock screen so it fits without scrolling.
    var keySize:CGFloat=72
    @State private var showsPassword=false
    var body:some View {
        VStack(spacing:keySize<72 ? 10 : 24) {
            if let digits=kind.digits {
                HStack(spacing:16) {
                    ForEach(0..<digits,id:\.self) { index in
                        Circle().fill(index<value.count ? Theme.mint : Theme.panel).frame(width:13,height:13)
                            .overlay(Circle().stroke(index<value.count ? Theme.mint : Theme.line,lineWidth:1))
                    }
                }.frame(maxWidth:.infinity).padding(.vertical,keySize<72 ? 8 : 16)
                    .accessibilityElement(children:.ignore).accessibilityLabel("App PIN")
                    .accessibilityValue("\(value.count) of \(digits) digits entered")
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:18),count:3),spacing:keySize<72 ? 10 : 14) {
                    ForEach(["1","2","3","4","5","6","7","8","9","","0","delete"],id:\.self) { key in
                        if key.isEmpty {Color.clear.frame(height:keySize).accessibilityHidden(true)}
                        else {
                            Button {
                                if key=="delete" {if !value.isEmpty {value.removeLast()}}
                                else if value.count<digits {value+=key}
                            } label: {
                                Group {if key=="delete" {Image(systemName:"delete.left").font(.system(size:21,weight:.light))}else{Text(key).font(.system(size:28,weight:.light,design:.rounded))}}
                                    .foregroundStyle(key=="delete" ? Theme.mint : Theme.text)
                                    .frame(width:keySize,height:keySize)
                                    .background(Theme.background,in:Circle())
                                    .overlay(Circle().stroke(Theme.mint.opacity(key=="delete" ? 0.5 : 0.28),lineWidth:1.2))
                                    .frame(maxWidth:.infinity)
                            }.buttonStyle(.plain).accessibilityLabel(key=="delete" ? "Delete last digit" : key)
                                .accessibilityIdentifier("appCode.\(key)")
                        }
                    }
                }.frame(maxWidth:310)
            } else {
                HStack(spacing:12) {
                    Group {
                        if showsPassword {TextField("App password",text:$value)}
                        else {SecureField("App password",text:$value)}
                    }
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .privacySensitive().accessibilityIdentifier("appCode.password")
                    Button {showsPassword.toggle()} label: {
                        Image(systemName:showsPassword ? "eye.slash" : "eye")
                            .font(.system(size:18,weight:.light)).foregroundStyle(Theme.mint)
                    }.accessibilityLabel(showsPassword ? "Hide password" : "Show password")
                }.padding(18)
                    .themedCard(18)
                    .themedOutline(18, Theme.line, 1)
            }
        }
    }
}
struct AppLockView:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @AppStorage(CodeRain.styleKey) private var codeRainStyle="dense"
    @EnvironmentObject private var wallet:WalletState
    @ObservedObject private var linkCenter = WalletLinkCenter.shared
    @Environment(\.scenePhase) private var phase
    @State private var code=""
    @State private var passphrase=""
    @State private var working=false
    @State private var confirmForgot=false
    private var needsPassphrase: Bool { wallet.keyPassphraseNeeded && passphrase.isEmpty }
    private func unlockWithCode() {
        guard !working,wallet.appCodeLoaded else{return}
        if needsPassphrase { wallet.notice = "Enter your key passphrase first."; code=""; return }
        working=true;let entered=code;code="";let phrase=passphrase
        Task {await wallet.unlock(code:entered,passphrase:phrase);passphrase="";working=false}
    }
    var body:some View {
        ScrollView {
            VStack(spacing:Theme.terminal ? 12 : 25) {
                if Theme.terminal {
                    TerminalLockHeader().padding(.top,4)
                } else {
                    Brand().frame(maxWidth:.infinity,alignment:.leading)
                    Image("Brand").resizable().scaledToFit().frame(width:58,height:58).padding(.top,24).accessibilityHidden(true)
                }
                Text("Welcome back.").font(Theme.editorial(Theme.terminal ? 26 : 34))
                // Build 132: a linked site asked while the app was locked; its request opens right after unlocking.
                if let site = linkCenter.waitingUnlock {
                    Label(L10n.f("%@ is waiting for your approval. Unlock to see the request.", WalletLinkProtocol.displayName(site)), systemImage: "link")
                        .font(Theme.subheadline).foregroundStyle(Theme.mint).multilineTextAlignment(.center).frame(maxWidth: 360)
                } else if linkCenter.waiting != nil {
                    // Build 162: Connect was tapped on a website; its name and code show right after unlocking.
                    Label("A website wants to connect. Unlock to check it.", systemImage: "link")
                        .font(Theme.subheadline).foregroundStyle(Theme.mint).multilineTextAlignment(.center).frame(maxWidth: 360)
                }
                Text(wallet.appCodeKind.map{"Enter your \($0.label.lowercased())."} ?? "Unlock with your device authentication.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                // Build 68: the key passphrase, a second seal on the stored wallet (asked every unlock when it is on).
                if wallet.keyPassphraseNeeded {
                    HStack(spacing:12) {
                        Image(systemName:"lock.shield").foregroundStyle(Theme.mint)
                        SecureField("Key passphrase",text:$passphrase).textContentType(.password)
                            .autocorrectionDisabled().textInputAutocapitalization(.never).privacySensitive()
                    }.padding(16).themedCard(18).themedOutline(18, Theme.line, 1).frame(maxWidth:360)
                }
                if let kind=wallet.appCodeKind {AppCodeEntry(kind:kind,value:$code,keySize:Theme.terminal ? 64 : 72)}
                // A PIN unlocks as soon as its last digit is entered (build 48/245); a password still uses the button.
                if wallet.appCodeKind?.digits == nil || working {
                    Button(working ? "Unlocking…" : "Unlock wallet") {unlockWithCode()}
                        .buttonStyle(MintButtonStyle()).disabled(working || !wallet.appCodeLoaded || wallet.appCodeKind.map{kind in kind.digits.map{code.count != $0} ?? code.isEmpty} == true)
                }
                if wallet.biometricEnabled {
                    Button("Unlock with \(wallet.biometricName)",systemImage:wallet.biometricName == "Face ID" ? "faceid" : "touchid") {
                        if needsPassphrase { wallet.notice = "Enter your key passphrase first."; return }
                        working=true;code="";let phrase=passphrase
                        Task {await wallet.unlock(usingBiometrics:true,passphrase:phrase);passphrase="";working=false}
                    }.disabled(working)
                }
                // With an app code set, Face ID is only offered when "Unlock with Face ID" is on.
                // Device authentication (which iOS runs as Face ID first) stays for recovery
                // under "Forgot app code?", and as the unlock when no app code exists.
                if wallet.appCodeKind == nil {
                    Button("Use device authentication") {
                        if needsPassphrase { wallet.notice = "Enter your key passphrase first."; return }
                        working=true;code="";let phrase=passphrase
                        Task {await wallet.unlock(usingDevice:true,passphrase:phrase);passphrase="";working=false}
                    }.disabled(working)
                }
                if let notice=wallet.notice {Text(L10n.t(notice)).font(Theme.footnote).foregroundStyle(.orange)}
                Button("Forgot app code?") {Task{await wallet.resetAppCode();code=""}}.font(Theme.footnote).disabled(working || wallet.authenticating)
                if wallet.keyPassphraseNeeded {
                    Button("Forgot key passphrase?") {confirmForgot=true}.font(Theme.footnote).disabled(working || wallet.authenticating)
                }
                if !Theme.terminal {
                    Text("Keep your recovery key safe. The app code can't recover a lost wallet.").font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                }
            }.padding(.horizontal,28).padding(.vertical,Theme.terminal ? 8 : 28).frame(maxWidth:460).frame(maxWidth:.infinity)
        }.background { ZStack { AmbientBackground(); if Theme.terminal {
            CodeRain(dense: codeRainStyle != "classic")
            // Keeps the text and buttons easy to read over the code.
            RadialGradient(colors:[Theme.background.opacity(0.88),Theme.background.opacity(0)],center:.center,startRadius:60,endRadius:360).ignoresSafeArea().allowsHitTesting(false)
        } } }.disabled(wallet.authenticating)
        .task {await wallet.loadAppCode()}
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.protectedDataDidBecomeAvailableNotification)) {_ in if !wallet.appCodeLoaded {Task {await wallet.loadAppCode()}}}
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)) {_ in if !wallet.appCodeLoaded {Task {await wallet.loadAppCode()}}}
        .onChange(of:phase){_,value in if value == .background {code="";passphrase=""}}
        .confirmationDialog("Forgot your key passphrase?",isPresented:$confirmForgot,titleVisibility:.visible) {
            Button("Remove this phone's copy",role:.destructive) {Task{await wallet.forgotKeyPassphrase()}}
            Button("Keep trying",role:.cancel) {}
        } message: {Text("A key passphrase can't be recovered. This removes the sealed wallet from this phone so you can restore it with your recovery key. Your funds stay on the blockchain. Without the recovery key they can't be restored.")}
        .onChange(of:code){_,value in if let digits=wallet.appCodeKind?.digits,value.count==digits {unlockWithCode()}}
        .onChange(of:wallet.appCodeLoaded){_,loaded in if loaded,let digits=wallet.appCodeKind?.digits,code.count==digits {unlockWithCode()}}
        .onDisappear {code=""}
    }
}
struct AppCodeSetupView:View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet:WalletState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var kind:AppCodeKind = .six
    @State private var code=""
    @State private var first=""
    @State private var confirming=false
    @State private var working=false
    @State private var error:String?
    var body:some View {
        ScrollView {
            VStack(spacing:24) {
                Brand().frame(maxWidth:.infinity,alignment:.leading)
                Text(confirming ? "Confirm your code." : "Make it personal.").font(Theme.editorial(32)).padding(.top,20)
                Text(confirming ? L10n.t("Enter the same code again.") : Device.say("Create an app lock. This is separate from your iPhone passcode.")).font(Theme.subheadline).foregroundStyle(Theme.secondary)
                if let error {
                    Label(L10n.t(error),systemImage:"exclamationmark.circle")
                        .font(Theme.subheadline).foregroundStyle(.orange)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityLabel("App lock error: \(error)")
                }
                if !confirming {
                    HStack(spacing:8) {
                        ForEach(AppCodeKind.allCases) { option in
                            Button {kind=option} label: {
                                Text(option.label).font(.caption.weight(.semibold)).lineLimit(1)
                                    .foregroundStyle(kind == option ? Color(hex:0x03100A) : Theme.text)
                                    .frame(maxWidth:.infinity).padding(.vertical,12)
                                    .background(kind == option ? Theme.mint : Theme.panel,in:Capsule())
                                    .overlay(Capsule().stroke(kind == option ? Theme.mint : Theme.line,lineWidth:1))
                            }.buttonStyle(.plain).accessibilityAddTraits(kind == option ? .isSelected : [])
                        }
                    }.accessibilityElement(children:.contain).accessibilityLabel("App lock type")
                    if kind == .four {Text("A 4-digit PIN is easier to guess. Six digits is recommended.").font(Theme.caption).foregroundStyle(Theme.secondary)}
                    if kind == .password {Text("Use 12–128 characters. This is not your wallet master key.").font(Theme.caption).foregroundStyle(Theme.secondary)}
                }
                AppCodeEntry(kind:kind,value:$code)
                Button(working ? "Saving…" : confirming ? "Save app lock" : "Continue") {advance()}.buttonStyle(MintButtonStyle()).disabled(working || code.isEmpty)
                if confirming {Button("Start again"){reset()}.font(Theme.footnote)}
                Text("Only on this phone. After ten wrong tries you reset it with Face ID or your passcode. Funds are never erased.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.padding(28).frame(maxWidth:460).frame(maxWidth:.infinity)
        }.background(AmbientBackground()).navigationTitle("App lock").navigationBarTitleDisplayMode(.inline).disabled(working)
        .onChange(of:kind){_,_ in reset()}
        .onChange(of:code){_,value in if let digits=kind.digits,value.count==digits,!working {advance()}}   // no Continue tap needed for a PIN
        .onChange(of:phase){_,value in if value == .background {reset()}}
        .onDisappear {reset()}
    }
    private func reset(){code="";first="";confirming=false;error=nil}
    private func advance() {
        do {
            try kind.validate(code)
            if !confirming {first=code;code="";confirming=true;error=nil;return}
            guard first==code else{code="";throw AppFailure("The codes did not match. Enter the same code again to confirm.")}
            let approved=code;let selected=kind;working=true;code="";first=""
            let firstSetup=wallet.appCodeKind == nil
            Task { @MainActor in
                defer{working=false}
                do{if firstSetup {BiometricOffer.pending=true};try await wallet.setAppCode(approved,kind:selected);if !wallet.locked{dismiss()}}
                catch{
                    if firstSetup {BiometricOffer.pending=false}
                    // Keep the confirmation page visible so a Keychain or app
                    // lock error cannot silently restart PIN setup.
                    confirming=true;first=approved;code=""
                    self.error=error.localizedDescription
                }
            }
        }catch{self.error=error.localizedDescription}
    }
}

/// Terminal look's lock-screen mark: the emblem in a glowing ring, then the wordmark.
struct TerminalLockHeader: View {
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                ForEach(0..<3) { ring in
                    Circle().stroke(Theme.mint.opacity(0.10 + Double(ring) * 0.08), lineWidth: 1)
                        .frame(width: 150 - CGFloat(ring) * 30, height: 150 - CGFloat(ring) * 30)
                }
                Circle().fill(Theme.background).frame(width: 74, height: 74)
                    .shadow(color: Theme.mint.opacity(0.55), radius: 20)
                Circle().stroke(Theme.mint, lineWidth: 3).frame(width: 74, height: 74)
                Image("Brand").resizable().scaledToFit().frame(width: 54, height: 54)
            }.frame(height: 152)
            Text("Parano1d").font(.system(size: 38, weight: .heavy)).foregroundStyle(Theme.text)
            Text("WALLET").font(.system(.footnote, design: .monospaced).weight(.medium)).tracking(9).foregroundStyle(Theme.mint)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Parano1d Wallet")
    }
}
