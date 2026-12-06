import SwiftUI
import LocalAuthentication

/// Signed messages from people who are not your contacts and whom you never messaged.
/// They never notify, never reach the Watch, and show text only. Payment requests inside
/// them stay closed until the sender is added as a contact from their own invitation.
struct MessageRequestsView: View {
    let identity:String
    @EnvironmentObject private var wallet:WalletState
    @State private var senders:[Sender]=[]
    @State private var error:String?
    @State private var busy=false
    @State private var working:String?
    @State private var blockCandidate:Sender?
    @State private var opened:String?
    /// Build 60/256 (owner: "no way to cancel an invite"): requests this phone sent that haven't been answered.
    @State private var sent:[ChatRequestStore.Pending]=[]
    @State private var cancelling:ChatRequestStore.Pending?
    struct Sender:Identifiable {
        let id:String
        let claimedName:String
        let card:[String:Any]?
        var packets:[MessageArchive.Packet]
        /// Build 58/254: the newest private chat request from this person, if they sent one.
        var request:(text:String,parsed:ChatRequest.Parsed)?
        /// Build 60/256: their newest request message was a withdrawal, so there's nothing to accept.
        var withdrawn=false
    }
    var body: some View {
        List {
            if senders.isEmpty && !busy {
                Text("No requests.").foregroundStyle(Theme.secondary).listRowBackground(Color.clear)
            }
            ForEach(senders) {sender in
                VStack(alignment:.leading,spacing:12) {
                    // A button, not a NavigationLink: a link would take over taps on Accept and Decline in the same row.
                    Button {opened=sender.id} label: {
                        HStack(spacing:12) {
                            PeerAvatar(identity:sender.id,name:sender.claimedName,size:40)
                            VStack(alignment:.leading,spacing:3) {
                                Text(sender.claimedName).font(Theme.headline)
                                Text(subtitle(sender)).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(2)
                            }
                            Spacer()
                            Image(systemName:"chevron.right").font(Theme.caption).foregroundStyle(Theme.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if sender.request != nil {
                        HStack(spacing:10) {
                            Button {accept(sender)} label: {
                                Group {if working == sender.id {ProgressView()} else {Text("Accept")}}.frame(maxWidth:.infinity)
                            }.buttonStyle(MintButtonStyle())
                            Button {decline(sender,block:false)} label: {Text("Decline").frame(maxWidth:.infinity)}
                                .buttonStyle(ThemedButtonStyle())
                        }.disabled(working != nil)
                    }
                }.padding(.vertical,6)
                .themedRow()
                .swipeActions {Button("Block contact",role:.destructive) {blockCandidate=sender}}
            }
            if !sent.isEmpty {
                Section("Sent by you") {
                    ForEach(sent,id:\.cardID) {request in
                        HStack(spacing:12) {
                            PeerAvatar(identity:request.cardID,name:request.card["name"] ?? "",size:36)
                            VStack(alignment:.leading,spacing:3) {
                                Text((request.card["name"] ?? "").isEmpty ? L10n.t("Unknown") : String((request.card["name"] ?? "").prefix(40))).font(Theme.headline)
                                Text(L10n.f("Waiting · sent %@",request.sent.formatted(.relative(presentation:.named)))).font(Theme.caption).foregroundStyle(Theme.secondary)
                            }
                            Spacer()
                            Button("Cancel") {cancelling=request}.buttonStyle(ThemedButtonStyle()).disabled(working != nil)
                        }.padding(.vertical,4)
                    }
                }.themedRow()
            }
            if let error {Text(error).font(Theme.caption).foregroundStyle(.orange).listRowBackground(Color.clear)}
            Section {} footer: {
                Text("People who aren't your contacts. Names aren't verified. Accepting adds them as a contact on both phones; messages stay end-to-end encrypted.")
            }
        }
        .scrollContentBackground(.hidden).background(AmbientBackground())
        .navigationDestination(item:$opened) {id in
            if let sender=senders.first(where:{$0.id==id}) {MessageRequestDetail(identity:identity,sender:sender,done:{Task {await load()}})}
        }
        .navigationTitle("Requests")
        .confirmationDialog("Block \(blockCandidate?.claimedName ?? "this person")?",isPresented:Binding(get:{blockCandidate != nil},set:{if !$0 {blockCandidate=nil}}),titleVisibility:.visible) {
            Button("Block and delete",role:.destructive) {if let sender=blockCandidate {decline(sender,block:true)}}
        } message: {Text("You won't receive their messages or requests. You can unblock them in Blocked contacts.")}
        .confirmationDialog("Cancel your chat request?",isPresented:Binding(get:{cancelling != nil},set:{if !$0 {cancelling=nil}}),titleVisibility:.visible) {
            Button("Cancel request",role:.destructive) {if let request=cancelling {withdraw(request)}}
            Button("Keep it",role:.cancel) {}
        } message: {Text("It's removed from their Requests. If they already accepted, you can still remove them from your contacts.")}
        .task {await load()}
    }
    private func subtitle(_ sender:Sender) -> String {
        if sender.withdrawn {return L10n.f("Withdrew their chat request · %@…",String(sender.id.prefix(8)))}
        if let request=sender.request {
            return request.parsed.note.isEmpty ? L10n.f("Wants to chat privately · %@…",String(sender.id.prefix(8))) : "“\(request.parsed.note)” · \(sender.id.prefix(8))…"
        }
        return sender.packets.count == 1 ? L10n.f("Unverified · %@… · 1 message",String(sender.id.prefix(8))) : L10n.f("Unverified · %@… · %@ messages",String(sender.id.prefix(8)),String(sender.packets.count))
    }
    private func accept(_ sender:Sender) {
        guard let request=sender.request,let card=sender.card else{return}
        working=sender.id;error=nil
        Task { @MainActor in
            defer {working=nil}
            do {
                _=try await ChatRequest.approve(request:request.text,sender:card,identity:identity,wallet:wallet)
                await load()
            } catch {self.error=error.localizedDescription}
        }
    }
    private func withdraw(_ request:ChatRequestStore.Pending) {
        working=request.cardID;error=nil
        Task { @MainActor in
            defer {working=nil}
            do {
                if let note=try await ChatRequest.withdraw(request.cardID,wallet:wallet) {error=note}
                sent=(try? await ChatRequestStore.shared.load()) ?? []
            } catch {self.error=error.localizedDescription}
        }
    }
    private func decline(_ sender:Sender,block:Bool) {
        Task { @MainActor in
            do {
                if block {PrivateChatBlocks.block(sender.id)}
                try await MessageArchive.shared.discardRequests(identity:identity,senderID:sender.id)
                await load()
            } catch {self.error=error.localizedDescription}
        }
    }
    private func load() async {
        busy=true;defer{busy=false}
        sent=((try? await ChatRequestStore.shared.load()) ?? []).sorted {$0.sent>$1.sent}
        do {
            let packets=try await MessageArchive.shared.requestPackets(identity:identity)
            var grouped:[String:[MessageArchive.Packet]]=[:]
            for packet in packets {grouped[packet.contactID,default:[]].append(packet)}
            let context=try? wallet.messagingSessionContext()
            var rows:[Sender]=[]
            for (id,list) in grouped {
                let sorted=list.sorted{$0.date>$1.date}
                var card:[String:Any]?;var name="Unknown sender"
                if let first=sorted.first,let envelope=try? JSONSerialization.jsonObject(with:first.envelope),
                   let inspected=try? await NativeCore.shared.call(["op":"chat_inspect","envelope":envelope,"now_ms":UInt64(Date().timeIntervalSince1970*1000)]),
                   let sender=inspected["sender"] as? [String:Any],sender["id"] as? String == id {
                    card=sender
                    if let claimed=sender["name"] as? String,!claimed.trimmingCharacters(in:.whitespaces).isEmpty {name=String(claimed.prefix(40))}
                }
                var request:(text:String,parsed:ChatRequest.Parsed)?
                var withdrawn=false
                if let card,let context {
                    for packet in sorted.prefix(5) {
                        guard let envelope=try? JSONSerialization.jsonObject(with:packet.envelope),
                              let opened=try? await WalletVault.shared.message(["op":"chat_open_archived","envelope":envelope,"contact":card,"now_ms":UInt64(Date().timeIntervalSince1970*1000)],context:context),
                              let text=opened["text"] as? String,let parsed=ChatRequest.parse(text),parsed.kind != .accepted else{continue}
                        // Newest first: a withdrawal after the request means there's nothing to accept.
                        if parsed.kind == .withdrawn {withdrawn=true} else {request=(text,parsed)}
                        break
                    }
                }
                rows.append(.init(id:id,claimedName:name,card:card,packets:sorted,request:request,withdrawn:withdrawn))
            }
            // Requests first, then other messages, newest first.
            senders=rows.sorted{
                if ($0.request != nil) != ($1.request != nil) {return $0.request != nil}
                return ($0.packets.first?.date ?? .distantPast)>($1.packets.first?.date ?? .distantPast)
            }
            error=nil
        } catch {self.error=error.localizedDescription}
    }
}

private struct MessageRequestDetail: View {
    let identity:String
    let sender:MessageRequestsView.Sender
    let done:()->Void
    @EnvironmentObject private var wallet:WalletState
    @Environment(\.dismiss) private var dismiss
    @State private var lines:[String:String]=[:]
    @State private var error:String?
    @State private var confirmBlock=false
    var body: some View {
        List {
            Section("From \(sender.claimedName) (unverified)") {
                Text("ID \(sender.id)").font(.caption.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
            }
            Section("Messages") {
                ForEach(sender.packets) {packet in
                    VStack(alignment:.leading,spacing:4) {
                        Text(lines[packet.id] ?? "Locked — unlock the wallet to read").font(Theme.body)
                        Text(packet.date.formatted(date:.abbreviated,time:.shortened)).font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                }
            }
            Section {
                Button("Delete these messages",role:.destructive) {discard(block:false)}
                Button("Block and delete",role:.destructive) {confirmBlock=true}
            } footer: {
                Text("To chat with this person, ask them to send a private chat request, or add them from their contact invitation.")
            }
            if let error {Text(L10n.t(error)).font(Theme.caption).foregroundStyle(.red)}
        }
        .navigationTitle("Request")
        .confirmationDialog("Block this sender?",isPresented:$confirmBlock,titleVisibility:.visible) {
            Button("Block and delete",role:.destructive) {discard(block:true)}
        } message: {Text("You won't receive their messages. Blocking can be undone in Blocked contacts, but deleted messages don't come back.")}
        .task {await open()}
    }
    private func open() async {
        guard let card=sender.card,let context=try? wallet.messagingSessionContext() else{return}
        for packet in sender.packets.prefix(MessageArchive.requestsPerSender) {
            guard let envelope=try? JSONSerialization.jsonObject(with:packet.envelope),
                  let result=try? await WalletVault.shared.message(["op":"chat_open_archived","envelope":envelope,"contact":card,"now_ms":UInt64(Date().timeIntervalSince1970*1000)],context:context),
                  result["id"] as? String == packet.id else {lines[packet.id]="This message can't be opened.";continue}
            if result["invoice"] != nil || result["payment"] != nil {
                lines[packet.id]="Contains a payment or payment request. Add this person as a contact to view it."
            } else if let text=result["text"] as? String {
                let plain=SharedAvatar.displayText(text)
                if let reason=PublicChatSafety.contentReason(plain) {lines[packet.id]="Message hidden: \(reason)."}
                else {lines[packet.id]=String(plain.prefix(2000))}
            } else {lines[packet.id]="Unsupported message."}
        }
    }
    private func discard(block:Bool) {
        Task {
            do {
                if block {PrivateChatBlocks.block(sender.id)}
                try await MessageArchive.shared.discardRequests(identity:identity,senderID:sender.id)
                done();dismiss()
            } catch {self.error=error.localizedDescription}
        }
    }
}
