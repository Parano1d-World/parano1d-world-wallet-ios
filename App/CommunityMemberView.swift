import SwiftUI

struct CommunityMemberView:View {
    let identity:String
    let name:String
    /// The member's signed public card from their post (build 58/254). nil when it isn't known.
    var card:[String:String]?=nil
    @EnvironmentObject private var wallet:WalletState
    @State private var saved:ConnectedContact?
    @State private var error:String?
    @State private var note=""
    @State private var pending=false
    @State private var sending=false
    @State private var isSelf=false
    @State private var confirmCancel=false
    var body:some View {
        Form {
            Section {
                HStack(spacing:14) {PeerAvatar(identity:identity,name:name,publicOnly:true);Text(name).font(Theme.editorial(26))}
                Text(identity).font(.caption.monospaced()).textSelection(.enabled)
                Text("A display name doesn't prove who someone is.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            // Build 57/253 (owner: "thats just a useless menu" — people in #parano1d don't have each other's number or
            // email): invitation swapping is no longer offered here. A member who is already a contact keeps Direct
            // message and Pay; otherwise one line says what's possible today.
            Section(saved == nil ? "Private chat" : "Contact actions") {
                if let saved {
                    NavigationLink {MessagingView(initialInvitation:saved.invitation)} label: {ThemedLabel("Direct message", systemImage: "message")}
                    NavigationLink {SendView(initialRecipient:saved.address)} label: {ThemedLabel("Pay · NOID, tokens or NFTs", systemImage: "arrow.up.right")}
                    NavigationLink {MessagingView(initialInvitation:saved.invitation,initialPaymentTools:true)} label: {ThemedLabel("Request payment or verify a receipt", systemImage: "doc.text")}
                } else if isSelf {
                    Text("This is you.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                } else if pending {
                    Label("Request sent. Waiting for \(name) to accept.",systemImage:"clock").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                    // Build 60/256 (owner: "no way to cancel an invite").
                    Button(role:.destructive) {confirmCancel=true} label: {Label("Cancel request",systemImage:"xmark.circle")}.disabled(sending || wallet.locked)
                } else if card != nil {
                    // Build 58/254 (owner: "clean and direct"): one note field and one button.
                    TextField("Add a note (optional)",text:$note,axis:.vertical).lineLimit(1...3).textInputAutocapitalization(.sentences)
                    Button {sendRequest()} label: {
                        Group {if sending {ProgressView()} else {Label("Request private chat",systemImage:"person.crop.circle.badge.plus")}}.frame(maxWidth:.infinity)
                    }.buttonStyle(MintButtonStyle()).disabled(sending || wallet.locked)
                    Text("They see your name and note. If they accept, you're added to each other's contacts. End-to-end encrypted.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                } else {
                    Text("Not a contact yet.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                }
            }.themedRow().buttonStyle(ThemedButtonStyle())
            if let error {Text(L10n.t(error)).foregroundStyle(.orange)}
        }.scrollContentBackground(.hidden).background(AmbientBackground()).navigationTitle("Member")
            .confirmationDialog("Cancel your chat request?",isPresented:$confirmCancel,titleVisibility:.visible) {
                Button("Cancel request",role:.destructive) {cancelRequest()}
                Button("Keep it",role:.cancel) {}
            } message: {Text("It's removed from their Requests. If they already accepted, you can still remove them from your contacts.")}
            .task {
                do {
                    pending = await ChatRequestStore.shared.isPending(identity)
                    if let own = try? await ChatRequest.ownIdentity(wallet) { isSelf = own.id == identity }
                    let contacts = try await ContactBook.shared.load()
                    if let match = contacts.first(where: { $0.id == identity }) {
                        let checked=try await ConnectedContact.inspect(match.invitation)
                        guard !Task.isCancelled,!wallet.locked,checked.id==identity,checked.address==match.address,checked.boxKey==match.boxKey else{return}
                        saved=checked
                    }
                } catch {self.error=error.localizedDescription}
            }
            .onChange(of:wallet.locked) {_,locked in if locked {saved=nil}}
    }
    private func cancelRequest() {
        sending=true;error=nil
        Task { @MainActor in
            defer {sending=false}
            do {
                if let note=try await ChatRequest.withdraw(identity,wallet:wallet) {error=note}
                pending=await ChatRequestStore.shared.isPending(identity)
            } catch {self.error=error.localizedDescription}
        }
    }
    private func sendRequest() {
        guard let card,!sending else{return}
        sending=true;error=nil
        Task { @MainActor in
            defer {sending=false}
            do {
                try await ChatRequest.send(.request,to:card,note:note,wallet:wallet)
                note="";pending=true
            } catch {self.error=error.localizedDescription}
        }
    }
}
