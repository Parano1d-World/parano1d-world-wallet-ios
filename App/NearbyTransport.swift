import Foundation
import Combine
@preconcurrency import CoreBluetooth

/// Event-driven BLE adapter with iOS background modes and state restoration. Each phone advertises and connects, giving two
/// independent acknowledged write streams. No website or seed reaches this class.
/// All delegates use the main queue. A link is a carrier, NOT an authenticated person.
@MainActor final class NearbyTransport:NSObject,ObservableObject,CBCentralManagerDelegate,CBPeripheralManagerDelegate,CBPeripheralDelegate {
    static let serviceID=CBUUID(string:"65D68A2D-F65A-4A18-AC79-D9DC654AE110")
    /// Build 127 (App Review, 19 Dec, guideline 2.1: background Bluetooth needs a demo video on every submission; owner,
    /// 22 Dec: "Drop it from this build but put it back in later build dont break it"). The App Store edition no longer
    /// declares the bluetooth-central/-peripheral background modes, so the relay runs while the app is open. Everything
    /// here follows the Info.plist: CoreBluetooth state restoration is only asked for when both modes are declared (asking
    /// without them stops the app). To bring background relaying back, add the two modes to UIBackgroundModes again.
    static func backgroundBluetooth(_ modes:[String]?) -> Bool {
        let declared=Set(modes ?? [])
        return declared.contains("bluetooth-central") && declared.contains("bluetooth-peripheral")
    }
    static let runsInBackground=backgroundBluetooth(Bundle.main.object(forInfoDictionaryKey:"UIBackgroundModes") as? [String])
    static func centralOptions(background:Bool) -> [String:Any]? {
        background ? [CBCentralManagerOptionRestoreIdentifierKey:"Parano1d.mesh.central.v1"] : nil
    }
    static func peripheralOptions(background:Bool) -> [String:Any]? {
        background ? [CBPeripheralManagerOptionRestoreIdentifierKey:"Parano1d.mesh.peripheral.v1"] : nil
    }
    /// What the connected line says, so it never promises background relaying this edition doesn't have.
    static var connectedStatus:String {
        runsInBackground ? "Mesh connected · background availability is managed by iOS" : "Mesh connected · relays while the app is open"
    }
    static let packetID=CBUUID(string:"65D68A2D-F65A-4A18-AC79-D9DC654AE111")
    /// Build 55/251 (owner's test: one phone's messages arrived, the other's never did). Until now each phone had to open
    /// its own connection to the other, so a chat needed two links and broke one way when only one formed. These two let
    /// the phone that was connected TO send as well: it notifies packets on `notifyID`, and the connecting phone confirms
    /// each one it accepted by writing its id to `ackID`. Older builds ignore both and keep working as before.
    static let notifyID=CBUUID(string:"65D68A2D-F65A-4A18-AC79-D9DC654AE112")
    static let ackID=CBUUID(string:"65D68A2D-F65A-4A18-AC79-D9DC654AE113")
    static let packetArrived=Notification.Name("Parano1dNearbyPacketArrived")
    @Published private(set) var enabled=false
    @Published private(set) var status="Nearby is off"
    @Published private(set) var links=0
    @Published private(set) var packets:[ValidatedMessage]=[]
    @Published private(set) var receivedCount=0
    @Published private(set) var writtenCount=0
    /// Build 53/249 (owner's test: one phone's messages never arrived, while it said "Bluetooth"): packets another phone
    /// has acknowledged, so a chat can say Sent instead of leaving everything at Bluetooth (waiting).
    @Published private(set) var deliveredIDs=Set<String>()
    /// Build 45/244 (owner: "not finding linked contact", Links 0 while "Searching…"): what Bluetooth is doing, shown
    /// under Links so a failed test says why.
    @Published private(set) var diagnostic=""
    private var bluetoothOn=false,advertising=false,lastRescan=Date.distantPast
    private var seen=Set<UUID>()
    private func describe() {
        diagnostic=(bluetoothOn ? "Bluetooth on" : "Bluetooth off")+(advertising ? " · visible to nearby phones" : " · not visible yet")+" · phones seen: \(seen.count)"
    }
    private var ownID=""
    private var relayOthers=false
    private var central:CBCentralManager?
    private var peripheral:CBPeripheralManager?
    private var characteristic:CBMutableCharacteristic?
    // Both-ways link (build 55/251). As the connected-to phone: who is listening, and what is going out to them.
    private var notifier:CBMutableCharacteristic?
    private var rebuildService=false
    private var subscribers:[UUID:CBCentral]=[:]
    private var outTransfers:[UUID:Transfer]=[:]
    private var outSent:[UUID:Set<String>]=[:]
    // As the connecting phone: where to confirm packets, and the packets arriving by notification.
    private var ackWriters:[UUID:CBCharacteristic]=[:]
    private var inbound:[UUID:NearbyFrameDecoder]=[:]
    private var inboundQueue:[UUID:[Data]]=[:]
    private var inboundBusy=Set<UUID>()
    private func updateLinks() {links=Set(writers.keys).union(subscribers.keys).count}
    private var connections:[UUID:CBPeripheral]=[:]
    /// Link check (owner's test on 58, 5 Dec: one phone said "connected" while the other had no link at all). A link
    /// counts as alive only while the other phone answers. After 10 s of silence this phone writes `ping` to the
    /// acknowledgement characteristic (every iOS 55+ and Android phone answers it); no answer within 5 s drops the link,
    /// which reconnects within seconds. Same timings as Android (`NearbyBle.checkLink`).
    private var heardAt:[UUID:Date]=[:]
    private var pingAt:[UUID:Date]=[:]
    static let linkQuiet:TimeInterval=10, linkAnswer:TimeInterval=5
    private var writers:[UUID:CBCharacteristic]=[:]
    private var streams:[UUID:NearbyFrameDecoder]=[:]
    private var seenAt:[UUID:Date]=[:]
    private var sent:[UUID:Set<String>]=[:]
    /// Packets a given nearby phone refused, with when. Build 53/249: a refusal only lasts two minutes, so a passing
    /// problem on the other phone (locked storage, a busy queue) never blocks a message for good.
    private var refused:[UUID:[String:Date]]=[:]
    private static let refusalLasts:TimeInterval=120
    private func isRefused(_ id:UUID,_ packet:String) -> Bool {
        guard let at=refused[id]?[packet] else{return false}
        return Date().timeIntervalSince(at)<Self.refusalLasts
    }
    private struct Transfer {let id:String;let bytes:Data;var offset=0;var pending=0;var lastProgress=Date()}
    private var transfers:[UUID:Transfer]=[:]
    private var generation=UUID()
    private var validating=Set<UUID>()
    private var timer:Timer?
    private var serviceAdded=false
    private var retryAfter:[UUID:Date]=[:]
    private var failures:[UUID:Int]=[:]

    func start(identity:String,carryOthers:Bool) {
        guard !enabled,identity.count==64 else{return}
        generation=UUID();ownID=identity;relayOthers=carryOthers;enabled=true;status="Starting Bluetooth…"
        central=CBCentralManager(delegate:self,queue:.main,options:Self.centralOptions(background:Self.runsInBackground))
        peripheral=CBPeripheralManager(delegate:self,queue:.main,options:Self.peripheralOptions(background:Self.runsInBackground))
        reloadStoredPackets()
        timer=Timer.scheduledTimer(withTimeInterval:2.5,repeats:true){[weak self] _ in Task { @MainActor [weak self] in self?.maintenance() }}
    }
    func reloadStoredPackets() {
        guard enabled else{return}
        let token=generation
        Task { @MainActor in
            do {
                let stored=try await NearbyPacketStore.shared.packets()
                for data in stored {
                    guard self.enabled,self.generation==token else{return}
                    // Stored data is not trusted merely because it was on disk.
                    if let packet=try? await ValidatedMessage.inspect(data) {
                        guard self.enabled,self.generation==token else{return}
                        if self.eligible(packet),!self.packets.contains(where:{$0.id==packet.id}) {self.packets.append(packet)}
                    }
                }
                self.pumpAll()
            } catch {if self.generation==token {self.status=error.localizedDescription}}
        }
    }
    func centralManager(_ manager:CBCentralManager,willRestoreState state:[String:Any]) {
        guard enabled else{return}
        let restored=state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for device in restored.prefix(2) {
            connections[device.identifier]=device;device.delegate=self
            if device.state == .connected {device.discoverServices([Self.serviceID])}
            else if device.state == .disconnected {manager.connect(device,options:nil)}
            giveUpLater(device)
        }
        status="Restoring mesh connections…"
    }
    func peripheralManager(_ manager:CBPeripheralManager,willRestoreState state:[String:Any]) {
        guard enabled else{return}
        let restored=state[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        if let service=restored.first(where:{$0.uuid==Self.serviceID}),
           let value=service.characteristics?.first(where:{$0.uuid==Self.packetID}) as? CBMutableCharacteristic {
            characteristic=value;serviceAdded=true
            if let out=service.characteristics?.first(where:{$0.uuid==Self.notifyID}) as? CBMutableCharacteristic,
               service.characteristics?.contains(where:{$0.uuid==Self.ackID}) == true {notifier=out}
            else {rebuildService=true}   // saved by a build without the both-ways link
        }
        status="Restoring mesh advertisement…"
    }
    func stop() {
        generation=UUID();enabled=false;timer?.invalidate();timer=nil
        central?.stopScan()
        for device in connections.values {central?.cancelPeripheralConnection(device)}
        peripheral?.stopAdvertising();peripheral?.removeAllServices()
        central?.delegate=nil;peripheral?.delegate=nil;central=nil;peripheral=nil;characteristic=nil
        connections.removeAll();writers.removeAll();streams.removeAll();seenAt.removeAll();sent.removeAll();transfers.removeAll();validating.removeAll();retryAfter.removeAll();failures.removeAll()
        notifier=nil;rebuildService=false;subscribers.removeAll();outTransfers.removeAll();outSent.removeAll()
        ackWriters.removeAll();inbound.removeAll();inboundQueue.removeAll();inboundBusy.removeAll()
        packets=[];links=0;ownID="";relayOthers=false;serviceAdded=false;refused.removeAll();status="Nearby is off"
    }
    private func eligible(_ packet:ValidatedMessage)->Bool {relayOthers || packet.senderID==ownID || packet.recipientID==ownID}
    /// Queues a verified packet. Returns nil (without error) when the packet is
    /// valid but outside this phone's carrying scope, so the sender can move on.
    @discardableResult
    func offer(_ data:Data) async throws -> ValidatedMessage? {
        guard enabled else{throw AppFailure("Turn Nearby on first.")}
        let token=generation
        let packet=try await ValidatedMessage.inspect(data)
        guard enabled,token==generation else{throw AppFailure("Nearby stopped.")}
        guard eligible(packet) else{return nil}
        if packets.contains(where:{$0.id==packet.id}) {pumpAll();return packet}
        var evict=try Self.makeRoom(for:packet,in:packets,ownID:ownID)
        do {try await NearbyPacketStore.shared.save(packet,evicting:evict)}
        catch {
            // Another packet may have been added while this one was being checked; make room
            // again against the current queue and retry once.
            guard enabled,token==generation else{throw error}
            evict=try Self.makeRoom(for:packet,in:packets,ownID:ownID)
            try await NearbyPacketStore.shared.save(packet,evicting:evict)
        }
        guard enabled,token==generation else{return packet}
        // Concurrent validation can finish while the disk write is suspended.
        guard !packets.contains(where:{$0.id==packet.id}) else{return packet}
        packets.removeAll{evict.contains($0.id)}
        packets.append(packet);pumpAll()
        return packet
    }
    nonisolated static let queueLimit=128, perSenderLimit=16, othersLimit=96
    /// Raw bytes; the store's 8 MB file limit holds base64, which is a third larger.
    nonisolated static let queueBytes=5*1024*1024+512*1024
    /// Fair carry queue: one sender can't fill it. When there's no room, the oldest packet of
    /// the busiest other sender makes way (never your own). Nothing new is refused, so no
    /// nearby phone marks a packet as permanently rejected.
    nonisolated static func makeRoom(for packet:ValidatedMessage,in queue:[ValidatedMessage],ownID:String) throws -> Set<String> {
        var kept=queue,evict=Set<String>()
        let own=packet.senderID==ownID
        func dropOldest(from sender:String?) -> Bool {
            let pool=kept.filter{$0.senderID != ownID && (sender == nil || $0.senderID == sender)}
            let target:String
            if let sender {target=sender}
            else {
                var counts:[String:Int]=[:];for p in pool {counts[p.senderID,default:0]+=1}
                guard let busiest=counts.max(by:{$0.value == $1.value ? $0.key > $1.key : $0.value < $1.value})?.key else{return false}
                target=busiest
            }
            guard let oldest=kept.filter({$0.senderID==target && $0.senderID != ownID}).min(by:{$0.expires<$1.expires}) else{return false}
            evict.insert(oldest.id);kept.removeAll{$0.id==oldest.id};return true
        }
        if !own {while kept.filter({$0.senderID==packet.senderID}).count>=perSenderLimit {guard dropOldest(from:packet.senderID) else{break}}}
        if !own {while kept.filter({$0.senderID != ownID}).count>=othersLimit {guard dropOldest(from:nil) else{break}}}
        while kept.count>=queueLimit || kept.reduce(packet.data.count,{$0+$1.data.count})>queueBytes {
            guard dropOldest(from:nil) else{throw AppFailure("Nearby queue is full.")}
        }
        return evict
    }
    func clearStoredPackets() async throws {
        guard !enabled else{throw AppFailure("Turn Nearby off before clearing carried packets.")}
        try await NearbyPacketStore.shared.clear()
    }
    private func maintenance() {
        guard enabled else{return}
        let now=Date();let milliseconds=UInt64(now.timeIntervalSince1970*1000)
        packets.removeAll{$0.expires<=milliseconds}
        for (id,date) in seenAt where now.timeIntervalSince(date)>30 {streams.removeValue(forKey:id);seenAt.removeValue(forKey:id)}
        // Build 54/250 (owner: "reconnect even faster, 5 seconds"): a write that hasn't moved in 5 seconds drops the link.
        for (id,transfer) in transfers where now.timeIntervalSince(transfer.lastProgress)>5 {
            if let device=connections[id] {central?.cancelPeripheralConnection(device)}
        }
        for (id,device) in connections where writers[id] != nil {
            if let asked=pingAt[id] {
                if now.timeIntervalSince(asked)>Self.linkAnswer {
                    pingAt.removeValue(forKey:id);status="A nearby phone stopped answering. Reconnecting…"
                    central?.cancelPeripheralConnection(device)
                }
            } else if transfers[id]==nil,now.timeIntervalSince(heardAt[id] ?? .distantPast)>Self.linkQuiet,let ack=ackWriters[id] {
                pingAt[id]=now
                device.writeValue(Data("ping".utf8),for:ack,type:.withResponse)
            }
        }
        if let peripheral,peripheral.state == .poweredOn,serviceAdded,!peripheral.isAdvertising {
            peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[Self.serviceID]])
        }
        if let peripheral,advertising != peripheral.isAdvertising {advertising=peripheral.isAdvertising;describe()}
        // A phone is reported once per scan; one seen while busy or backing off would never be tried again.
        // With no working link, scan afresh every 10 seconds so a nearby phone is always found.
        if writers.isEmpty,central?.state == .poweredOn,now.timeIntervalSince(lastRescan)>=5 {
            lastRescan=now
            central?.stopScan()
            central?.scanForPeripherals(withServices:[Self.serviceID],options:[CBCentralManagerScanOptionAllowDuplicatesKey:false])
        }
        pumpAll()
    }
    func centralManagerDidUpdateState(_ manager:CBCentralManager) {
        guard enabled else{return}
        bluetoothOn = manager.state == .poweredOn
        if manager.state == .poweredOn {lastRescan=Date();manager.scanForPeripherals(withServices:[Self.serviceID],options:[CBCentralManagerScanOptionAllowDuplicatesKey:false]);status="Searching for nearby iPhones…"}
        else if manager.state == .unauthorized {status="Bluetooth isn't allowed for Parano1d. Allow it in iOS Settings → Parano1d."}
        else if manager.state == .poweredOff {status="Bluetooth is off. Turn it on in Control Center (Airplane mode turns it off)."}
        else {status="Bluetooth isn't available right now."}
        describe()
    }
    func peripheralManagerDidUpdateState(_ manager:CBPeripheralManager) {
        guard enabled else{return}
        if manager.state == .poweredOn,rebuildService {rebuildService=false;serviceAdded=false;manager.removeAllServices()}
        if manager.state == .poweredOn,!serviceAdded {
            serviceAdded=true
            let value=CBMutableCharacteristic(type:Self.packetID,properties:[.write],value:nil,permissions:[.writeable])
            let out=CBMutableCharacteristic(type:Self.notifyID,properties:[.notify],value:nil,permissions:[.readable])
            let ack=CBMutableCharacteristic(type:Self.ackID,properties:[.write],value:nil,permissions:[.writeable])
            characteristic=value;notifier=out
            let service=CBMutableService(type:Self.serviceID,primary:true);service.characteristics=[value,out,ack];manager.add(service)
        } else if manager.state == .poweredOn {
            // Build 48/245 (owner: one phone "not visible yet", Links 0): after iOS restores the service it isn't
            // always advertised again, so the other phone can't connect. Advertise whenever it isn't.
            if !manager.isAdvertising {manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[Self.serviceID]])}
            advertising=manager.isAdvertising;describe()
        } else {
            serviceAdded=false;advertising=false;describe()
            // Bluetooth went off: nobody is listening any more.
            subscribers.removeAll();outTransfers.removeAll();outSent.removeAll();updateLinks()
        }
    }
    // MARK: Both-ways link, connected-to side (build 55/251)
    func peripheralManager(_ manager:CBPeripheralManager,central:CBCentral,didSubscribeTo characteristic:CBCharacteristic) {
        guard enabled,characteristic.uuid==Self.notifyID else{return}
        subscribers[central.identifier]=central;outSent[central.identifier]=outSent[central.identifier] ?? [];outTransfers.removeValue(forKey:central.identifier)
        updateLinks();status=Self.connectedStatus
        pumpOut(central.identifier)
    }
    func peripheralManager(_ manager:CBPeripheralManager,central:CBCentral,didUnsubscribeFrom characteristic:CBCharacteristic) {
        guard characteristic.uuid==Self.notifyID else{return}
        subscribers.removeValue(forKey:central.identifier);outTransfers.removeValue(forKey:central.identifier);outSent.removeValue(forKey:central.identifier)
        updateLinks()
    }
    func peripheralManagerIsReady(toUpdateSubscribers manager:CBPeripheralManager) {
        guard enabled else{return}
        for id in Array(subscribers.keys){pumpOut(id)}
    }
    /// Sends queued packets to a phone that connected to this one. iOS gives the same phone a different id in each
    /// direction, so when both links exist a packet can arrive twice; the receiver keeps one copy (packets are matched
    /// by id) and confirms it either way. A packet counts as delivered only when the other phone confirms it (see the
    /// acknowledgement in didReceiveWrite); packets that phone sent us are never sent back to it.
    private func pumpOut(_ id:UUID) {
        guard enabled,let central=subscribers[id],let notifier,let manager=peripheral else{return}
        var rounds=0
        while rounds<4096 {
            rounds+=1
            if outTransfers[id]==nil {
                let now=UInt64(Date().timeIntervalSince1970*1000)
                guard let packet=packets.first(where:{$0.expires>now && !(outSent[id] ?? []).contains($0.id)}),
                      let frame=try? NearbyFrameDecoder.encode(packet.data) else{return}
                outTransfers[id]=Transfer(id:packet.id,bytes:frame)
            }
            guard var transfer=outTransfers[id] else{return}
            let length=min(512,central.maximumUpdateValueLength,transfer.bytes.count-transfer.offset)
            guard length>0 else{outTransfers.removeValue(forKey:id);return}
            // false means the send queue is full; iOS calls peripheralManagerIsReady when there is room again.
            guard manager.updateValue(transfer.bytes.subdata(in:transfer.offset..<transfer.offset+length),for:notifier,onSubscribedCentrals:[central]) else{return}
            transfer.offset+=length;transfer.lastProgress=Date()
            if transfer.offset==transfer.bytes.count {outSent[id,default:[]].insert(transfer.id);outTransfers.removeValue(forKey:id)}
            else {outTransfers[id]=transfer}
        }
    }
    func peripheralManager(_ manager:CBPeripheralManager,didAdd service:CBService,error:Error?) {
        guard enabled else{return}
        if let error {status=error.localizedDescription;return}
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[Self.serviceID]])
    }
    func peripheralManagerDidStartAdvertising(_ manager:CBPeripheralManager,error:Error?) {
        guard enabled else{return}
        if let error {advertising=false;status="Couldn't become visible to nearby phones: "+error.localizedDescription} else {advertising=true}
        describe()
    }
    func centralManager(_ manager:CBCentralManager,didDiscover device:CBPeripheral,advertisementData:[String:Any],rssi RSSI:NSNumber) {
        if enabled,seen.insert(device.identifier).inserted {describe()}
        guard enabled,connections.count<2,connections[device.identifier]==nil,
              (retryAfter[device.identifier] ?? .distantPast)<=Date() else{return}
        connections[device.identifier]=device;device.delegate=self
        manager.connect(device,options:nil)
        giveUpLater(device)
    }
    /// A connection that hasn't become a working link in 8 seconds (was 15) is dropped and its slot freed. Cancelling a
    /// pending connection doesn't always produce a callback, so without this two stuck attempts blocked every new link.
    private func giveUpLater(_ device:CBPeripheral) {
        let token=generation,id=device.identifier
        DispatchQueue.main.asyncAfter(deadline:.now()+8){[weak self] in
            guard let self,self.generation==token,self.writers[id]==nil,let device=self.connections[id] else{return}
            self.central?.cancelPeripheralConnection(device)
            self.remove(device)
        }
    }
    func centralManager(_ manager:CBCentralManager,didConnect device:CBPeripheral) {guard enabled else{return};device.discoverServices([Self.serviceID])}
    func centralManager(_ manager:CBCentralManager,didFailToConnect device:CBPeripheral,error:Error?) {remove(device)}
    func centralManager(_ manager:CBCentralManager,didDisconnectPeripheral device:CBPeripheral,error:Error?) {remove(device)}
    private func remove(_ device:CBPeripheral) {
        // Already removed (a late callback after a timeout): nothing more to do.
        guard connections[device.identifier] != nil || writers[device.identifier] != nil else{return}
        connections.removeValue(forKey:device.identifier);writers.removeValue(forKey:device.identifier);transfers.removeValue(forKey:device.identifier);sent.removeValue(forKey:device.identifier)
        ackWriters.removeValue(forKey:device.identifier);inbound.removeValue(forKey:device.identifier);inboundQueue.removeValue(forKey:device.identifier);inboundBusy.remove(device.identifier)
        heardAt.removeValue(forKey:device.identifier);pingAt.removeValue(forKey:device.identifier)
        updateLinks()
        guard enabled else{return}
        // Re-discover after a bounded backoff; never treat a broken ATT write as
        // delivery. The signed packet remains in the local queue for retry.
        if failures[device.identifier] == nil,failures.count>=32,
           let oldest=retryAfter.min(by:{$0.value<$1.value})?.key {
            failures.removeValue(forKey:oldest);retryAfter.removeValue(forKey:oldest)
        }
        let count=min(6,(failures[device.identifier] ?? 0)+1)
        failures[device.identifier]=count
        // Build 54/250: try again within 5 seconds at most (was up to 60), so a dropped link comes back quickly.
        let delay=Double(min(5,1<<count))
        retryAfter[device.identifier]=Date().addingTimeInterval(delay)
        status="Link ended. Reconnecting when nearby; saved packets are retained."
        let token=generation
        let id=device.identifier
        DispatchQueue.main.asyncAfter(deadline:.now()+delay){[weak self] in
            guard let self,self.enabled,self.generation==token,
                  self.connections[id]==nil,self.central?.state == .poweredOn else{return}
            self.central?.stopScan()
            self.central?.scanForPeripherals(withServices:[Self.serviceID],options:[CBCentralManagerScanOptionAllowDuplicatesKey:false])
        }
    }
    func peripheral(_ device:CBPeripheral,didDiscoverServices error:Error?) {
        guard enabled,error==nil,let service=device.services?.first(where:{$0.uuid==Self.serviceID}) else{central?.cancelPeripheralConnection(device);return}
        device.discoverCharacteristics([Self.packetID,Self.notifyID,Self.ackID],for:service)
    }
    func peripheral(_ device:CBPeripheral,didDiscoverCharacteristicsFor service:CBService,error:Error?) {
        guard enabled,error==nil,let value=service.characteristics?.first(where:{$0.uuid==Self.packetID && $0.properties.contains(.write)}) else{central?.cancelPeripheralConnection(device);return}
        writers[device.identifier]=value;heardAt[device.identifier]=Date();pingAt.removeValue(forKey:device.identifier)
        updateLinks();retryAfter.removeValue(forKey:device.identifier);failures.removeValue(forKey:device.identifier)
        // Both-ways link (build 55/251): also listen on this connection, so the other phone can send without its own link.
        if let out=service.characteristics?.first(where:{$0.uuid==Self.notifyID && $0.properties.contains(.notify)}),
           let ack=service.characteristics?.first(where:{$0.uuid==Self.ackID}) {
            ackWriters[device.identifier]=ack;inbound[device.identifier]=NearbyFrameDecoder();inboundQueue[device.identifier]=[]
            device.setNotifyValue(true,for:out)
        }
        status=Self.connectedStatus;pump(device.identifier)
    }
    /// Build 53/249: when the other phone restarts Bluetooth (airplane mode, Settings) its service is added again and the
    /// one this phone found stops working, so writes go nowhere. Find it again on the same link.
    func peripheral(_ device:CBPeripheral,didModifyServices invalidatedServices:[CBService]) {
        guard enabled,invalidatedServices.contains(where:{$0.uuid==Self.serviceID}) else{return}
        writers.removeValue(forKey:device.identifier);transfers.removeValue(forKey:device.identifier);sent.removeValue(forKey:device.identifier)
        ackWriters.removeValue(forKey:device.identifier);inbound.removeValue(forKey:device.identifier);inboundQueue.removeValue(forKey:device.identifier);inboundBusy.remove(device.identifier)
        updateLinks()
        device.discoverServices([Self.serviceID])
    }
    // MARK: Both-ways link, connecting side (build 55/251)
    /// A piece of a packet the other phone sent over this phone's own connection.
    func peripheral(_ device:CBPeripheral,didUpdateValueFor characteristic:CBCharacteristic,error:Error?) {
        guard enabled,error==nil,characteristic.uuid==Self.notifyID,let data=characteristic.value,!data.isEmpty else{return}
        let id=device.identifier
        heardAt[id]=Date();pingAt.removeValue(forKey:id)
        do {
            var decoder=inbound[id] ?? NearbyFrameDecoder();let frames=try decoder.feed(data);inbound[id]=decoder
            guard !frames.isEmpty else{return}
            inboundQueue[id,default:[]].append(contentsOf:frames)
            guard inboundQueue[id,default:[]].count<=32 else{throw AppFailure("Too many nearby packets waiting.")}
            drainInbound(id)
        } catch {
            // A broken stream can't be repaired in place: drop the link, which reconnects within seconds and starts clean.
            inbound.removeValue(forKey:id);inboundQueue.removeValue(forKey:id)
            central?.cancelPeripheralConnection(device)
        }
    }
    /// Checks and saves arrived packets one at a time, and confirms each to the phone that sent it.
    private func drainInbound(_ id:UUID) {
        guard enabled,!inboundBusy.contains(id),let frame=inboundQueue[id]?.first else{return}
        inboundQueue[id]?.removeFirst();inboundBusy.insert(id)
        let token=generation
        Task { @MainActor in
            var confirmed:String?
            var accepted=false
            do {
                if let packet=try await self.offer(frame) {confirmed=packet.id;accepted=true;self.sent[id,default:[]].insert(packet.id)}
                else {confirmed=(try? await ValidatedMessage.inspect(frame))?.id}   // valid, but not one this phone carries
            } catch {
                if self.enabled,self.generation==token {self.status="Packet rejected: \(error.localizedDescription)"}
            }
            guard self.enabled,self.generation==token else{return}
            self.inboundBusy.remove(id)
            if confirmed != nil {self.receivedCount+=1}
            if let confirmed,let bytes=confirmed.data(using:.utf8),bytes.count<=128,
               let device=self.connections[id],let ack=self.ackWriters[id] {
                device.writeValue(bytes,for:ack,type:.withResponse)
            }
            if accepted {NotificationCenter.default.post(name:Self.packetArrived,object:nil)}
            self.drainInbound(id)
        }
    }
    /// Retry everything waiting for nearby phones now, including packets an earlier link answered with an error.
    func retryNow() { refused.removeAll(); pumpAll() }
    private func pumpAll(){
        let now=UInt64(Date().timeIntervalSince1970*1000)
        packets.removeAll{$0.expires<=now}
        for id in Array(writers.keys){pump(id)}
        for id in Array(subscribers.keys){pumpOut(id)}
    }
    private func pump(_ id:UUID) {
        guard enabled,let device=connections[id],let value=writers[id] else{return}
        if transfers[id]==nil {
            let now=UInt64(Date().timeIntervalSince1970*1000)
            guard let packet=packets.first(where:{$0.expires>now && !(sent[id] ?? []).contains($0.id) && !isRefused(id,$0.id)}),let frame=try? NearbyFrameDecoder.encode(packet.data) else{return}
            transfers[id]=Transfer(id:packet.id,bytes:frame)
        }
        guard var transfer=transfers[id],transfer.pending==0 else{return}
        let length=min(512,device.maximumWriteValueLength(for:.withResponse),transfer.bytes.count-transfer.offset)
        guard length>0 else{return}
        transfer.pending=length;transfers[id]=transfer
        device.writeValue(transfer.bytes.subdata(in:transfer.offset..<transfer.offset+length),for:value,type:.withResponse)
    }
    func peripheral(_ device:CBPeripheral,didWriteValueFor characteristic:CBCharacteristic,error:Error?) {
        // Any answered write means the other phone is there (link check).
        if enabled,error==nil {heardAt[device.identifier]=Date();pingAt.removeValue(forKey:device.identifier)}
        guard enabled,characteristic.uuid==Self.packetID,var transfer=transfers[device.identifier] else{return}
        if (error as? CBATTError)?.code == .insufficientResources {
            // Build 48/245: "busy, still checking your last packet" — send the same piece again shortly, keep the link.
            transfer.pending=0;transfers[device.identifier]=transfer
            let id=device.identifier,token=generation
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5){[weak self] in
                guard let self,self.enabled,self.generation==token else{return};self.pump(id)
            }
            return
        }
        guard error==nil else{
            // A refusal on the final fragment means the phone rejected this packet;
            // skip it for that phone. An earlier failure is a broken link: retry later.
            // Only a real rejection (the packet failed its checks) is remembered; a busy or broken link is retried.
            if transfer.offset+transfer.pending==transfer.bytes.count,(error as? CBATTError)?.code == .unlikelyError {
                if refused[device.identifier,default:[:]].count>=256 {refused[device.identifier]=[:]}
                refused[device.identifier,default:[:]][transfer.id]=Date()
                // Build 53/249: the link itself is fine; skip this packet for now and keep sending the rest.
                transfers.removeValue(forKey:device.identifier);pump(device.identifier);return
            }
            status="Nearby write interrupted; retry after reconnecting.";central?.cancelPeripheralConnection(device);return
        }
        transfer.offset+=transfer.pending;transfer.pending=0;transfer.lastProgress=Date()
        if transfer.offset==transfer.bytes.count {
            sent[device.identifier,default:[]].insert(transfer.id);transfers.removeValue(forKey:device.identifier);writtenCount+=1
            if deliveredIDs.count>=1024 {deliveredIDs.removeAll()}
            deliveredIDs.insert(transfer.id)
        }else{transfers[device.identifier]=transfer}
        pump(device.identifier)
    }
    func peripheralManager(_ manager:CBPeripheralManager,didReceiveWrite requests:[CBATTRequest]) {
        guard let first=requests.first else{return}
        // Both-ways link (build 55/251): the connecting phone confirms a packet it accepted from this phone.
        if first.characteristic.uuid==Self.ackID {
            if enabled,requests.count==1,first.offset==0,let data=first.value,data.count<=128,
               let packetID=String(data:data,encoding:.utf8),packets.contains(where:{$0.id==packetID}) {
                if deliveredIDs.count>=1024 {deliveredIDs.removeAll()}
                deliveredIDs.insert(packetID);writtenCount+=1
            }
            manager.respond(to:first,withResult:.success);return
        }
        // This protocol uses one short write per ATT request; reject prepared batches.
        // Build 44/243 (owner's Bluetooth test: some messages never arrived): "still checking your last packet" is a
        // busy answer the sender retries, not a rejection it remembers forever.
        guard !validating.contains(first.central.identifier) else{manager.respond(to:first,withResult:.insufficientResources);return}
        guard enabled,requests.count==1,first.offset==0,first.characteristic.uuid==Self.packetID,let data=first.value,data.count<=512 else{manager.respond(to:first,withResult:.unlikelyError);return}
        let id=first.central.identifier
        guard streams[id] != nil || streams.count<4 else{manager.respond(to:first,withResult:.insufficientResources);return}
        do {
            var decoder=streams[id] ?? NearbyFrameDecoder();let frames=try decoder.feed(data)
            guard frames.count<=1 else{throw AppFailure("One packet at a time is required.")}
            streams[id]=decoder;seenAt[id]=Date()
            guard let packet=frames.first else{manager.respond(to:first,withResult:.success);return}
            validating.insert(id);let token=generation
            Task { @MainActor in
                do {
                    let accepted=try await self.offer(packet)
                    guard self.enabled,self.generation==token else{return}
                    self.validating.remove(id);self.receivedCount+=1
                    // It came from that phone, so there's no need to send it back over the both-ways link.
                    if let accepted {self.outSent[id,default:[]].insert(accepted.id)}
                    manager.respond(to:first,withResult:.success)
                    // Lets the app import a message for this wallet right away (and notify),
                    // instead of waiting for a chat screen to open.
                    if accepted != nil {NotificationCenter.default.post(name:Self.packetArrived,object:nil)}
                } catch {
                    // Build 53/249: only a packet that fails its own checks is refused. Anything else (storage not ready,
                    // queue busy) answers "try again", so the other phone resends it instead of giving up.
                    let invalid=(try? await ValidatedMessage.inspect(packet)) == nil
                    guard self.enabled,self.generation==token else{return}
                    self.validating.remove(id);self.streams.removeValue(forKey:id);self.status="Packet rejected: \(error.localizedDescription)"
                    manager.respond(to:first,withResult:invalid ? .unlikelyError : .insufficientResources)
                }
            }
        }catch{streams.removeValue(forKey:id);manager.respond(to:first,withResult:.invalidAttributeValueLength)}
    }
}
