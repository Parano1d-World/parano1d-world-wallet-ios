//! Minimal on-device node bridge. No secrets and no web-accessible dispatcher.
mod balance;
mod guardian;
mod mesh_refresh;
mod payment_plan;
mod payment_epoch;
mod payment_expiry;
mod market_history;
mod native_planning_snapshot;
mod native_port;
#[path="../../Native/src/payment_journal.rs"]
mod payment_journal;
use std::ffi::{c_char,CString};
use serde_json::{json,Value};
fn checked_parent(result:&Value,expected:Option<&str>)->Result<String,String> {
    if result["ok"]!=true {return Err("Device node synchronization did not verify a parent".into());}
    let parent=result["result"]["verified"]["block_hash"].as_str().ok_or("Verified parent is missing")?;
    if parent.len()!=64 || !parent.bytes().all(|b|b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {return Err("Invalid verified parent".into());}
    if expected.is_some_and(|hash|hash!=parent){return Err("Reviewed parent is not the device's verified tip. Refresh markets and review again".into());}
    Ok(parent.to_owned())
}
/// Build 101/298: the installed token data must be at the verified block before a token action is planned.
fn native_caught_up(result:&Value)->Result<(),String> {
    let short=|text:&str|text.chars().take(160).collect::<String>();
    let verified=result["verified"]["height"].as_u64();
    match (verified,result["native_state"]["height"].as_u64()) {
        (Some(chain),Some(at)) if at<chain => {
            let issue=result["native_state"]["sync_issue"].as_str().or(result["native_state_error"].as_str()).unwrap_or("still downloading");
            Err(format!("Token data is catching up: block {at} of {chain} ({})",short(issue)))
        }
        (_,None) => Err(format!("Token data is catching up: {}",short(result["native_state_error"].as_str().unwrap_or("not installed yet")))),
        _ => Ok(()),
    }
}
fn receipt_request(mut request:Value)->Result<Value,String> {
    let id=request["expected_txid"].as_str().ok_or("Expected transaction ID is required")?;
    if id.len()!=64 || !id.bytes().all(|b|b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {return Err("Invalid transaction ID".into());}
    let receipt=request["receipt_hex"].as_str().ok_or("Receipt is required")?;
    if receipt.is_empty() || receipt.len()>262144 || receipt.len()%2!=0 || !receipt.bytes().all(|b|b.is_ascii_hexdigit()) {return Err("Invalid receipt encoding".into());}
    let directory=request["data_dir"].as_str().ok_or("Verified node directory is required")?;
    let bundle=paramo1d::courier_api::accepted_bundle(std::path::Path::new(directory)).map_err(|_|"Synchronize the device node before verifying receipts")?;
    request["bundle"]=json!(bundle);
    // Check only the already accepted local boundary. Never start network sync
    // implicitly from a receipt supplied by an explorer or another person.
    request.as_object_mut().unwrap().remove("data_dir");
    Ok(request)
}
fn execute(bytes:&[u8])->Value {
    let result=(||->Result<Value,String>{
        let mut request:Value=serde_json::from_slice(bytes).map_err(|_|"Invalid node request")?;
        match request["op"].as_str() {
            Some("node_status"|"node_active"|"node_trim_memory"|"native_state_ready"|"sync_once"|"native_holdings"|"native_planning_probe"|"native_swap_probe"|"native_prepare"|"native_listings"|"native_collections"|"native_markets"|"native_state_space"|"receipt_check"|"wallet_balance"|"wallet_balance_light"|"transaction_status"|"transaction_evidence"|"payment_plan"|"payment_prefetch"|"payment_epoch_check"|"broadcast_send"|"native_submit"|"settle_payment"|"verify_parent"|"expire_payment"|"payment_outcome"|"market_history"|"chain_identity"|"source_crosscheck"|"verified_seal_key"|"block_times"|"mesh_request_info"|"mesh_export"|"mesh_import"|"guardian_chain"|"guardian_find"|"guardian_send")=>{},
            _=>return Err("Unsupported node operation".into())
        }
        // Optional extra node endpoints from Settings → Network (failover only).
        balance::set_extra_endpoints(&request["rpc_endpoints_extra"]);
        if let Some(object)=request.as_object_mut(){object.remove("rpc_endpoints_extra");}
        if request["op"]=="native_state_ready" {
            // iOS 239: true when this phone's saved chain is already fully verified in this process, so a token/NFT read
            // only needs a header from that verified file and can run while a chain check is in progress. False means
            // the read must wait its turn as before (never a second full verification beside the chain check).
            let ready=request["data_dir"].as_str().and_then(|d|paramo1d::courier_api::accepted_bundle(std::path::Path::new(d)).ok())
                .is_some_and(|bundle|paramo1d::verified_in_process(&bundle).is_some());
            return Ok(json!({"ok":true,"result":{"ready":ready}}));
        }
        if request["op"]=="block_times" {
            // iOS 237 (owner: "missing times on received"): the time of each block, read from this phone's own verified
            // chain headers, for history rows that only know their block. Local read; nothing is sent anywhere.
            let directory=std::path::Path::new(request["data_dir"].as_str().ok_or("Missing device node directory")?);
            let bundle=paramo1d::courier_api::accepted_bundle(directory).map_err(|e|e.to_string())?;
            let verified=paramo1d::verified_in_process(&bundle).ok_or("No verified chain in memory yet")?;
            let mut headers=std::fs::File::open(bundle.join("headers.bin")).map_err(|e|e.to_string())?;
            let mut times=serde_json::Map::new();
            for height in request["heights"].as_array().ok_or("Missing block heights")?.iter().take(200).filter_map(Value::as_u64) {
                if height<=verified.height() {
                    let header=paramo1d::headers::read_header(&mut headers,height).map_err(|e|e.to_string())?;
                    times.insert(height.to_string(),json!(header.timestamp));
                }
            }
            return Ok(json!({"ok":true,"result":{"times":times}}));
        }
        if request["op"]=="verified_seal_key" {
            // iOS 237: the app hands over the key for sealed verification records (from the device Keychain, different
            // for every app build). An empty or invalid key clears it, and every launch then verifies in full as before.
            let key=request["key"].as_str().and_then(|text|hex::decode(text).ok()).and_then(|bytes|<[u8;32]>::try_from(bytes).ok());
            paramo1d::set_verified_seal_key(key);
            return Ok(json!({"ok":true,"result":{"sealing":key.is_some()}}));
        }
        if request["op"]=="chain_identity" {
            return Ok(json!({"ok":true,"result":{
                "chain_id":hex::encode(noid_chain::state::native_assets::native_chain_id()),
                "genesis_header_hex":hex::encode(noid_chain::consensus::genesis::genesis_header().to_bytes())
            }}));
        }
        if request["op"]=="market_history" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return market_history::run(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="expire_payment" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return payment_expiry::run(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="payment_outcome" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return payment_expiry::outcome(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="verify_parent" {
            let chain=hex::encode(noid_chain::state::native_assets::native_chain_id());
            if request["expected_chain"].as_str()!=Some(chain.as_str()){return Err("Requested chain does not match the device's pinned chain".into());}
            let expected=match request.get("expected_parent_hash") {
                None=>None,
                Some(value)=>Some(value.as_str().ok_or("Invalid expected parent")?.to_owned())
            };
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            // Build 101/298 (owner's recording 14 Dec: a stake stopped at "Native State is behind the verified parent").
            // A token action the person is approving now may retry the token-data catch-up at once, instead of waiting
            // out the 5-minute pause a background failure leaves; and it learns plainly if that data is still behind.
            let native=request["native"]==true;
            if let Some(map)=request.as_object_mut() {map.remove("native");}
            if native {
                if let Some(directory)=request["data_dir"].as_str() {let _=std::fs::remove_file(std::path::Path::new(directory).join("native-catchup-failure.json"));}
            }
            request["op"]=json!("sync_once");
            let result=paramo1d::courier_api::execute(&serde_json::to_vec(&request).map_err(|_|"Invalid state request")?);
            let parent=checked_parent(&result,expected.as_deref())?;
            if native {native_caught_up(&result["result"])?;}
            return Ok(json!({"ok":true,"result":{"verified_parent_hash":parent,"chain_id":chain}}));
        }
        if request["op"]=="settle_payment" {
            let directory=request["journal_directory"].as_str().ok_or("Missing payment storage")?;
            let mut journal=payment_journal::Journal::open(std::path::Path::new(directory))?;
            let pending=journal.entry(request["expected_txid"].as_str().ok_or("Missing payment identity")?).ok_or("No pending payment")?;
            let expected=pending["txid"].as_str().ok_or("Invalid pending identity")?.to_owned();
            if request["expected_txid"].as_str()!=Some(expected.as_str()){return Err("Receipt differs from pending payment".into());}
            request["op"]=json!("receipt_check");
            request=receipt_request(request)?;
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            let result=paramo1d::courier_api::execute(&serde_json::to_vec(&request).map_err(|_|"Invalid settlement request")?);
            if result["ok"]!=true || result["result"]["verified"]!=true || result["result"]["finalized"]!=true || result["result"]["txid"]!=expected {return Err("Payment is not independently verified as finalized; reservation retained".into());}
            journal.mark_finalized(&expected,result["result"]["height"].as_u64().ok_or("Missing settlement height")?)?;
            return Ok(result);
        }
        if request["op"]=="payment_plan" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            // Coins and output slots held by unsettled payments are never planned again.
            // Read from the ledger (claims are checked against each entry's own bytes),
            // never from caller-supplied lists; the lock is released before network work.
            if let Some(directory)=request["journal_directory"].as_str() {
                let journal=payment_journal::Journal::open(std::path::Path::new(directory))?;
                let open=journal.unresolved_entries();drop(journal);
                if open.iter().any(|e|e["claims"]["exclusive"]==true) {
                    return Err("A transaction that reserves your whole wallet is still settling. Try again once it confirms".into());
                }
                let packets:Vec<Value>=open.iter().map(|e|json!({"epoch_anchor":e["claims"]["epoch_anchor"],
                    "inputs":e["claims"]["inputs"].as_array().map(|a|a.iter().map(|i|json!({"slot_index":i[0],"creation_id":i[1]})).collect::<Vec<_>>()).unwrap_or_default(),
                    "outputs":e["claims"]["outputs"]})).collect();
                request["reservations"]=json!(packets);
            } else {
                request.as_object_mut().map(|o|o.remove("reservations"));
            }
            if request["use_cached"]!=true {
                if let Some(snapshot)=mempool_snapshot(&request) {request["mempool"]=snapshot;}
            } else {request.as_object_mut().map(|o|o.remove("mempool"));}
            return payment_plan::run(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="payment_prefetch" {
            // Read-only warm-up when Send opens: connects to peers and reads their pending list. Nothing is planned,
            // reserved or signed here.
            let peers=mempool_snapshot(&request).and_then(|s|s["peers"].as_u64()).unwrap_or(0);
            return Ok(json!({"ok":true,"result":{"peers":peers}}));
        }
        if request["op"]=="native_swap_probe" {
            return Ok(json!({"ok":true,"result":native_port::swap_probe(&request)?}));
        }
        if request["op"]=="native_planning_probe" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            let parent=request["expected_parent_hash"].as_str().ok_or("Expected verified parent is required")?;
            let response=paramo1d::courier_api::execute(&serde_json::to_vec(&request).map_err(|_|"Invalid native probe")?);
            if response["ok"]!=true {return Ok(response);}
            native_planning_snapshot::Snapshot::parse(&response["result"],parent)?;
            return Ok(response);
        }
        if request["op"]=="native_prepare" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            let directory=request["journal_directory"].as_str().ok_or("Missing protected wallet storage")?;
            let journal=payment_journal::Journal::open(std::path::Path::new(directory))?;
            // Several transactions may be pending; the planner never touches a slot an
            // unsettled one uses (claims are checked against each entry's own bytes).
            let open=journal.unresolved_entries();drop(journal);
            if open.iter().any(|e|e["claims"]["exclusive"]==true) {
                return Err("A transaction that reserves your whole wallet is still settling. Try again once it confirms".into());
            }
            if open.len()>=payment_journal::MAX_UNRESOLVED {return Err("Twenty transactions are pending. Wait for some to confirm".into());}
            let mut reserved=std::collections::HashSet::new();
            for entry in &open {
                for item in entry["claims"]["inputs"].as_array().into_iter().flatten() {if let Some(slot)=item[0].as_u64(){reserved.insert(slot as u32);}}
                for item in entry["claims"]["outputs"].as_array().into_iter().flatten() {if let Some(slot)=item.as_u64(){reserved.insert(slot as u32);}}
            }
            // Peers' pending transactions: their slots are avoided and their fees set the floor.
            let mut floor=0;
            let pool=mempool_snapshot(&request);
            if let Some(snapshot)=pool.as_ref() {
                for item in snapshot["inputs"].as_array().into_iter().flatten() {if let Some(slot)=item[0].as_u64(){reserved.insert(slot as u32);}}
                for item in snapshot["outputs"].as_array().into_iter().flatten() {if let Some(slot)=item.as_u64(){reserved.insert(slot as u32);}}
                floor=snapshot["floor"].as_u64().unwrap_or(0);
            }
            let plan=native_port::prepare_with_pool(&request,reserved,floor,pool.as_ref())?;
            return Ok(json!({"ok":true,"result":plan}));
        }
        // Guardian Vault (1 Jan 2027).
        if let Some(op @ ("guardian_chain"|"guardian_find"|"guardian_send"))=request["op"].as_str().map(str::to_owned).as_deref() {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            if op=="guardian_chain" {if let Some(pending)=mempool_snapshot(&request){request["mempool"]=pending;}}
            let out=match op {"guardian_chain"=>guardian::chain(&request),"guardian_find"=>guardian::find(&request),_=>{forget_mempool_snapshot();guardian::send(&request)}};
            return out.map(|v|json!({"ok":true,"result":v})).map_err(|e|e.to_string());
        }
        if request["op"]=="native_submit" {
            forget_mempool_snapshot();
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            let directory=request["journal_directory"].as_str().ok_or("Missing protected payment storage")?;
            let journal=payment_journal::Journal::open(std::path::Path::new(directory))?;
            let saved=journal.entry(request["expected_txid"].as_str().ok_or("Missing native transaction identity")?).ok_or("No saved native authorization")?;
            let id=saved["txid"].as_str().ok_or("Missing saved transaction identity")?;
            if saved["state"]!="authorized" || saved["operation_kind"]!="native" || request["expected_txid"].as_str()!=Some(id) {
                return Err("Saved native authorization does not match this submission".into());
            }
            let chain=noid_chain::state::native_assets::native_chain_id();
            if saved["chain_id"]!=hex::encode(chain) {return Err("Saved authorization belongs to another chain".into());}
            let signed=saved["intent_hex"].as_str().ok_or("Missing saved signed intent")?;
            let identity=payment_expiry::native_identity(signed,chain).map_err(|e|e.to_string())?;
            if identity.txid!=id || saved["owner"]!=identity.owner {return Err("Signed native intent differs from the payment journal".into());}
            // Release the journal lock before network I/O. It is immutable while
            // authorized except for independently verified settlement or expiry.
            let intent=signed.to_owned();let id=id.to_owned();drop(journal);
            // Peers mode: straight to mainnet peers, never an endpoint.
            if request["paranoid_mode"].as_bool()==Some(true) {
                let path=request["artifacts"].as_str().ok_or("Missing verification parameters")?;
                let bytes=hex::decode(&intent).map_err(|e|e.to_string())?;
                let peers=paramo1d::peer_broadcast(std::path::Path::new(path),bytes,&id).map_err(|e|e.to_string())?;
                return Ok(json!({"ok":true,"result":{"submitted":true,"txid":id,"confirmed":false,"via":"peers","p2p":peers}}));
            }
            // Identical signed bytes to each endpoint in turn, then directly to peers.
            let mut last=String::from("No node endpoint answered");
            for endpoint in balance::endpoints() {
                let mut rpc=match paramo1d::rpc::Rpc::new(&endpoint){Ok(rpc)=>rpc,Err(error)=>{last=error.to_string();continue;}};
                match rpc.call("submitTxIntent",json!([intent])) {
                    Ok(response)=>{
                        if response.as_str()!=Some(id.as_str()) {return Err("Node returned a different native transaction ID; saved authorization retained".into());}
                        return Ok(json!({"ok":true,"result":{"submitted":true,"txid":id,"confirmed":false,"via":endpoint}}));
                    }
                    Err(error) if error.to_string().contains("BadEpochAnchor")=>{
                        // An included operation can outlive its admission epoch.
                        // The lookup is only a relay hint, never verified settlement.
                        let known=rpc.call("getTx",json!([id])).map_err(|e|e.to_string())?;
                        if known.is_null(){return Err(error.to_string());}
                        return Ok(json!({"ok":true,"result":{"submitted":true,"txid":id,"confirmed":false,"already_known":true}}));
                    }
                    Err(error)=>last=error.to_string(),
                }
            }
            if let Some(path)=request["artifacts"].as_str() {
                let bytes=hex::decode(&intent).map_err(|e|e.to_string())?;
                if let Ok(peers)=paramo1d::peer_broadcast(std::path::Path::new(path),bytes,&id) {
                    return Ok(json!({"ok":true,"result":{"submitted":true,"txid":id,"confirmed":false,"via":"peers","p2p":peers}}));
                }
            }
            return Err(last);
        }
        if request["op"]=="payment_epoch_check" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return payment_epoch::run(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="source_crosscheck" {
            return balance::crosscheck(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        // Mesh refresh (iOS 68 / 264): public chain data only; the import is checked by the same verifier as a peer download.
        if request["op"]=="mesh_request_info" {
            return mesh_refresh::request_info(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|format!("{e:#}"));
        }
        if request["op"]=="mesh_export" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return mesh_refresh::export(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|format!("{e:#}"));
        }
        if request["op"]=="mesh_import" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return mesh_refresh::import(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|format!("{e:#}"));
        }
        if request["op"]=="wallet_balance_light" {
            return balance::light(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="wallet_balance" {
            paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
            return balance::run(&request).map(|result|json!({"ok":true,"result":result})).map_err(|e|e.to_string());
        }
        if request["op"]=="transaction_evidence" {
            let location=request["location"].as_object().ok_or("Missing transaction location")?;
            let txid=request["txid"].as_str().ok_or("Missing transaction ID")?;
            if txid.len()!=64 || !txid.bytes().all(|v|v.is_ascii_hexdigit()) || location.get("tx_hash").and_then(Value::as_str)!=Some(txid) {return Err("Transaction lookup identity mismatch".into());}
            let block=request["block_hex"].as_str().ok_or("Missing block body")?;
            if block.len()>4*1024*1024 || block.len()%2!=0 || !block.bytes().all(|v|v.is_ascii_hexdigit()){return Err("Invalid supplied block".into());}
            request["op"]=json!("transaction_status");
        } else if request["op"]=="transaction_status" || request["op"]=="broadcast_send" {if request["op"]=="broadcast_send" {forget_mempool_snapshot();}request["rpc"]=json!(balance::PUBLIC_RPC);request["rpc_endpoints"]=json!(balance::endpoints());}
        if request["op"]=="receipt_check" {request=receipt_request(request)?;}
        paramo1d::ensure_verification_hardware().map_err(|e|e.to_string())?;
        Ok(paramo1d::courier_api::execute(&serde_json::to_vec(&request).map_err(|_|"Invalid request")?))
    })();
    result.unwrap_or_else(|error|json!({"ok":false,"error":error}))
}
/// Node calls run off Swift's background threads, whose ~512 KB stacks deep proof
/// verification can overflow (a stack overflow ends the app; it cannot be caught).
/// Network work runs on one long-lived 64 MB-stack thread, so the P2P connection
/// (kept per thread) stays open between syncs instead of reconnecting each time.
/// Local State reads and status checks get their own short-lived 64 MB thread so they
/// never wait behind a long sync.
const NODE_STACK:usize=64*1024*1024;
type NodeJob=(Vec<u8>,std::sync::mpsc::Sender<Value>);
fn failed()->Value {json!({"ok":false,"error":"Node operation failed"})}
fn guarded(request:&[u8])->Value {std::panic::catch_unwind(||execute(request)).unwrap_or_else(|_|failed())}
/// The single network worker (it owns the cached peer connection). It can be replaced: a step that
/// overruns its deadline is cancelled and, if it still doesn't return, abandoned, so later steps never
/// queue behind it (one stuck step must never leave the node paused).
static WORKER:std::sync::Mutex<Option<(u64,std::sync::mpsc::Sender<NodeJob>)>>=std::sync::Mutex::new(None);
static WORKER_GENERATION:std::sync::atomic::AtomicU64=std::sync::atomic::AtomicU64::new(0);
fn spawn_network_worker()->Option<std::sync::mpsc::Sender<NodeJob>> {
    let (sender,jobs)=std::sync::mpsc::channel::<NodeJob>();
    std::thread::Builder::new().name("paranoid-node-network".into()).stack_size(NODE_STACK)
        .spawn(move||{for (request,reply) in jobs {let _=reply.send(guarded(&request));}})
        .ok().map(|_|sender)
}
fn network_worker()->Option<(u64,std::sync::mpsc::Sender<NodeJob>)> {
    let mut slot=WORKER.lock().unwrap_or_else(|e|e.into_inner());
    if slot.is_none() {
        let generation=WORKER_GENERATION.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
        *slot=spawn_network_worker().map(|sender|(generation,sender));
    }
    slot.clone()
}
fn retire_network_worker(stuck:u64) {
    let mut slot=WORKER.lock().unwrap_or_else(|e|e.into_inner());
    if slot.as_ref().is_some_and(|(generation,_)|*generation==stuck) {*slot=None;}
}
/// Plain words for a network step, used in the time-out message.
fn step_words(op:&str)->&'static str {
    match op {
        "payment_plan"|"native_prepare"|"native_planning_probe"=>"preparing the review",
        "payment_prefetch"=>"pre-loading",
        "payment_epoch_check"|"verify_parent"=>"checking the latest block",
        "broadcast_send"|"native_submit"|"guardian_send"=>"sending",
        "transaction_status"|"transaction_evidence"|"settle_payment"|"expire_payment"|"payment_outcome"=>"checking the transaction",
        "source_crosscheck"=>"cross-checking your coins",
        "wallet_balance"|"wallet_balance_light"|"sync_once"=>"checking the chain",
        "mesh_export"|"mesh_import"=>"refreshing through a nearby phone",
        _=>"talking to the network",
    }
}
/// Longest any one network step may take (queue wait included). Chain sync keeps its own longer budget.
fn network_deadline(op:&str)->std::time::Duration {
    std::time::Duration::from_secs(match op {
        // Build 58 (owner's iPad, 5 Dec 09:35: "Chain check 90.1 s" failing again and again): wallet_balance runs
        // the whole chain sync first, so on a device's first sync (several minutes on an iPad) a 90 s limit stopped it
        // every time and it never finished. It now has the same budget as the sync itself.
        "sync_once"|"wallet_balance"|"mesh_export"|"mesh_import"=>900,
        "broadcast_send"|"native_submit"|"guardian_send"=>45,
        "guardian_chain"=>900,
        "payment_plan"|"native_prepare"|"native_planning_probe"|"verify_parent"|"payment_epoch_check"=>60,
        "payment_prefetch"=>15,
        "source_crosscheck"=>40,
        "transaction_status"|"transaction_evidence"|"settle_payment"|"expire_payment"|"receipt_check"|"charge_check"=>90,
        _=>180,
    })
}
/// Best effort: peers' pending transactions. Planning still works without it (as before).
/// A snapshot read in the last 20 s is reused (opening Send reads one ahead of time, so Review is quick).
/// It only steers coin choice and the fee estimate: your own pending payments come from the journal and the
/// network itself rejects any conflict, so a slightly older snapshot can never allow a double spend.
static MEMPOOL_CACHE:std::sync::Mutex<Option<(std::time::Instant,Value)>>=std::sync::Mutex::new(None);
const MEMPOOL_CACHE_SECONDS:u64=20;
fn mempool_snapshot(request:&Value)->Option<Value> {
    if let Some((at,snapshot))=MEMPOOL_CACHE.lock().unwrap_or_else(|e|e.into_inner()).clone() {
        if at.elapsed()<std::time::Duration::from_secs(MEMPOOL_CACHE_SECONDS) {return Some(snapshot);}
    }
    let path=request["artifacts"].as_str()?;
    let snapshot=paramo1d::peer_mempool_snapshot(std::path::Path::new(path)).ok()?;
    let fresh=(snapshot["peers"].as_u64()?>0).then_some(snapshot)?;
    *MEMPOOL_CACHE.lock().unwrap_or_else(|e|e.into_inner())=Some((std::time::Instant::now(),fresh.clone()));
    Some(fresh)
}
fn forget_mempool_snapshot() {*MEMPOOL_CACHE.lock().unwrap_or_else(|e|e.into_inner())=None;}
fn local_operation(request:&[u8])->bool {
    let parsed=serde_json::from_slice::<Value>(request).ok();
    let op=parsed.as_ref().and_then(|v|v["op"].as_str().map(str::to_owned));
    // iOS 235: a plan from this phone's saved verified data needs no network, so it no longer queues behind a chain
    // check or coin check on the network worker. It reads only saved files (replaced by rename, never in place) and the
    // shared verified cache; if the saved data changes underneath it, it fails and Review plans live as before.
    // iOS 236: the same for the final check before signing when it uses this phone's fresh verified boundary, and for
    // the light balance check of the person's other wallets. Only when the saved chain was already fully verified in
    // this process: otherwise the step goes to the network worker as before (never two full verifications at once).
    if let Some(request)=parsed.as_ref() {
        let cached_plan=op.as_deref()==Some("payment_plan") && request["use_cached"]==true;
        let cached_check=op.as_deref()==Some("payment_epoch_check") && request["fresh_boundary"]==true;
        let light_balance=op.as_deref()==Some("wallet_balance_light");
        if cached_plan || cached_check || light_balance {
            return request["data_dir"].as_str().and_then(|d|paramo1d::courier_api::accepted_bundle(std::path::Path::new(d)).ok())
                .is_some_and(|bundle|paramo1d::verified_in_process(&bundle).is_some());
        }
    }
    matches!(op.as_deref(),Some("node_status"|"node_active"|"node_trim_memory"|"native_holdings"|"native_listings"
        |"native_collections"|"native_markets"|"chain_identity"|"verified_seal_key"|"block_times"|"native_state_ready"))
}
fn run_on_node_thread(request:Vec<u8>)->Value {
    // iOS 231: start over with a fresh mainnet connection. The current network worker is retired; any step it is still
    // running finishes on its own, and the next network step starts a new worker that dials peers from scratch.
    // Used when chain checks keep failing, after a network switch, and after a long time in the background.
    if serde_json::from_slice::<Value>(&request).ok().and_then(|v|v["op"].as_str().map(str::to_owned)).as_deref()==Some("node_reconnect") {
        // Read the generation and release the lock before retiring (retire_network_worker locks it again).
        let current=WORKER.lock().unwrap_or_else(|e|e.into_inner()).as_ref().map(|(generation,_)|*generation);
        if let Some(generation)=current {retire_network_worker(generation);}
        return json!({"ok":true,"result":{"reconnecting":true}});
    }
    if !local_operation(&request) {
        if let Some((generation,worker))=network_worker() {
            let op=serde_json::from_slice::<Value>(&request).ok().and_then(|v|v["op"].as_str().map(str::to_owned)).unwrap_or_default();
            let (reply,answer)=std::sync::mpsc::channel();
            if worker.send((request.clone(),reply)).is_ok() {
                use std::sync::mpsc::RecvTimeoutError;
                let limit=network_deadline(&op);
                match answer.recv_timeout(limit) {
                    Ok(value)=>return value,
                    Err(RecvTimeoutError::Disconnected)=>{retire_network_worker(generation);return failed();}
                    Err(RecvTimeoutError::Timeout)=>{
                        // Cancel cooperative waits, give the step a moment to unwind, then stop waiting for it.
                        let _=paramo1d::courier_api::execute(br#"{"op":"node_active","active":false}"#);
                        let _=paramo1d::courier_api::execute(br#"{"op":"node_active","active":true}"#);
                        if let Ok(value)=answer.recv_timeout(std::time::Duration::from_secs(5)) {return value;}
                        retire_network_worker(generation);
                        return json!({"ok":false,"timed_out":true,"network_unavailable":true,
                            "error":format!("The network didn't answer in time while {} ({} s). Nothing was signed or sent. Try again in a moment.",step_words(&op),limit.as_secs())});
                    }
                }
            }
        }
    }
    std::thread::Builder::new().name("paranoid-node".into()).stack_size(NODE_STACK)
        .spawn(move||guarded(&request)).ok().and_then(|worker|worker.join().ok()).unwrap_or_else(failed)
}
/// Input must reference length readable bytes. Call sync off the UI thread.
#[no_mangle]
pub unsafe extern "C" fn paranoid_node_call(input:*const u8,length:usize)->*mut c_char {
    let value=if input.is_null()||length>4*1024*1024 { json!({"ok":false,"error":"Invalid node request size"}) }
    else { run_on_node_thread(unsafe{std::slice::from_raw_parts(input,length)}.to_vec()) };
    CString::new(value.to_string()).unwrap().into_raw()
}
/// Free exactly once, only pointers returned by paranoid_node_call.
#[no_mangle]
pub unsafe extern "C" fn paranoid_node_free(value:*mut c_char){if !value.is_null(){drop(unsafe{CString::from_raw(value)});}}
#[cfg(test)]
mod tests { use super::*;
    #[test] fn freshly_verified_parent_is_explicit_and_fail_closed() {
        let hash="a".repeat(64);
        let result=json!({"ok":true,"result":{"verified":{"block_hash":hash}}});
        assert_eq!(checked_parent(&result,None).unwrap(),hash);
        assert!(checked_parent(&result,Some(&hash)).is_ok());
        assert!(checked_parent(&result,Some(&"b".repeat(64))).is_err());
        assert!(checked_parent(&json!({"ok":false,"result":{"verified":{"block_hash":hash}}}),None).is_err());
        assert!(checked_parent(&json!({"ok":true,"result":{"verified":{"block_hash":"bad"}}}),None).is_err());
        assert!(checked_parent(&json!({"ok":true,"result":{}}),None).is_err());
    }
    #[test] fn receipt_requires_expected_identity() {
        assert!(receipt_request(json!({"receipt_hex":"00"})).unwrap_err().contains("transaction ID"));
        assert!(receipt_request(json!({"expected_txid":"a".repeat(64),"receipt_hex":"0"})).is_err());
        assert!(receipt_request(json!({"expected_txid":"a".repeat(64),"receipt_hex":"zz"})).is_err());
        assert!(receipt_request(json!({"expected_txid":"a".repeat(64),"receipt_hex":"00".repeat(131073)})).is_err());
    }
    #[test] fn receipt_uses_only_accepted_local_bundle() {
        let dir=std::env::temp_dir().join(format!("paranoid-receipt-{}",std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("accepted.json"),br#"{"bundle":"candidate-test"}"#).unwrap();
        let request=receipt_request(json!({"expected_txid":"a".repeat(64),"receipt_hex":"00","data_dir":dir,"bundle":"untrusted"})).unwrap();
        assert_eq!(request["bundle"],json!(dir.join("candidate-test")));
        assert!(request.get("data_dir").is_none());
        std::fs::write(dir.join("accepted.json"),br#"{"bundle":"candidate-../../outside"}"#).unwrap();
        assert!(receipt_request(json!({"expected_txid":"a".repeat(64),"receipt_hex":"00","data_dir":dir})).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test] fn rejects_wallet_secret_operations(){assert_eq!(execute(br#"{"op":"profile","seed_hex":"00"}"#)["ok"],false);}
    #[test] fn rejects_arbitrary_operations(){assert_eq!(execute(br#"{"op":"walletSend"}"#)["ok"],false);}
    #[test] fn returns_only_the_pinned_chain_identity(){
        let result=execute(br#"{"op":"chain_identity"}"#);
        assert_eq!(result["ok"],true);
        assert_eq!(result["result"]["chain_id"],hex::encode(noid_chain::state::native_assets::native_chain_id()));
        assert_eq!(result["result"]["genesis_header_hex"],hex::encode(noid_chain::consensus::genesis::genesis_header().to_bytes()));
    }
    #[test] fn token_data_must_be_at_the_verified_block(){
        assert!(super::native_caught_up(&json!({"verified":{"height":10},"native_state":{"height":10}})).is_ok());
        let behind=super::native_caught_up(&json!({"verified":{"height":10},"native_state":{"height":8,"sync_issue":"peers busy"}})).unwrap_err();
        assert!(behind.contains("block 8 of 10") && behind.contains("peers busy"));
        assert!(super::native_caught_up(&json!({"verified":{"height":10},"native_state_error":"x"})).is_err());
    }
    #[test] fn rejects_other_chain_before_market_state_network_access(){let result=execute(&serde_json::to_vec(&json!({"op":"verify_parent","expected_chain":"0".repeat(64),"expected_parent_hash":"1".repeat(64)})).unwrap());assert_eq!(result["ok"],false);assert!(result["error"].as_str().unwrap().contains("pinned chain"));}
    #[test] fn mobile_derivation_matches_wallet_core() {
        let secret=paramo1d::courier_api::spend_secret(&[7;32],0);
        assert_eq!(noid_poseidon2b::primitives::derive_address(&secret).to_bech32(),"o1lhhsuqy5d35c3zarhnuj7kpywrke5wwsr8ukc6x8y4dvhe38vs2qzg2759");
    }
}
#[cfg(test)]
mod node_thread_tests {
    use super::*;
    /// The worker is shared by the whole process, so tests that inspect or replace it must not run at the same time.
    static SERIAL:std::sync::Mutex<()>=std::sync::Mutex::new(());
    #[test] fn reconnect_starts_a_fresh_network_worker() {
        let _serial=SERIAL.lock().unwrap_or_else(|e|e.into_inner());
        let _=run_on_node_thread(br#"{"op":"nope"}"#.to_vec());
        let before=network_worker().map(|(generation,_)|generation).unwrap();
        let answer=run_on_node_thread(br#"{"op":"node_reconnect"}"#.to_vec());
        assert_eq!(answer["ok"],true);
        let _=run_on_node_thread(br#"{"op":"nope"}"#.to_vec());
        let after=network_worker().map(|(generation,_)|generation).unwrap();
        assert_ne!(before,after,"the next network step must use a new worker (fresh peer connection)");
    }
    #[test] fn network_calls_reuse_one_thread_and_local_calls_do_not_wait() {
        let _serial=SERIAL.lock().unwrap_or_else(|e|e.into_inner());
        // Unsupported operations still return an error (no crash) through both routes.
        let network=run_on_node_thread(br#"{"op":"nope"}"#.to_vec());
        assert_eq!(network["ok"],false);
        assert!(local_operation(br#"{"op":"native_holdings"}"#));
        assert!(local_operation(br#"{"op":"native_state_ready"}"#));
        assert!(!local_operation(br#"{"op":"sync_once"}"#));
        let first=network_worker().map(|(generation,_)|generation);
        let _=run_on_node_thread(br#"{"op":"also_nope"}"#.to_vec());
        assert_eq!(first,network_worker().map(|(generation,_)|generation));
        // A stuck worker is retired and the next network call gets a fresh one.
        retire_network_worker(first.unwrap());
        let _=run_on_node_thread(br#"{"op":"nope_again"}"#.to_vec());
        assert_ne!(first,network_worker().map(|(generation,_)|generation));
        assert!(network_deadline("broadcast_send")<network_deadline("sync_once"));
        assert_eq!(network_deadline("payment_prefetch").as_secs(),15);
        // A first sync runs inside wallet_balance; it must never get less time than sync_once.
        assert!(network_deadline("wallet_balance")>=network_deadline("sync_once"));
        assert_eq!(step_words("payment_plan"),"preparing the review");
        // Cached steps run off the network worker only when the saved chain is already verified in this process.
        assert!(!local_operation(br#"{"op":"payment_plan","use_cached":true}"#));
        assert!(!local_operation(br#"{"op":"payment_plan","use_cached":true,"data_dir":"/nonexistent"}"#));
        assert!(!local_operation(br#"{"op":"payment_epoch_check","fresh_boundary":true,"data_dir":"/nonexistent"}"#));
        assert!(!local_operation(br#"{"op":"wallet_balance_light","data_dir":"/nonexistent"}"#));
        assert!(local_operation(br#"{"op":"verified_seal_key"}"#));
        assert!(local_operation(br#"{"op":"block_times"}"#));
        assert_eq!(execute(br#"{"op":"block_times","heights":[1],"data_dir":"/nonexistent"}"#)["ok"],false);
        let set=execute(br#"{"op":"verified_seal_key","key":"0909090909090909090909090909090909090909090909090909090909090909"}"#);
        assert_eq!(set["result"]["sealing"],true);
        let cleared=execute(br#"{"op":"verified_seal_key","key":"zz"}"#);
        assert_eq!(cleared["result"]["sealing"],false);
        assert!(!local_operation(br#"{"op":"payment_plan","use_cached":false}"#));
        assert!(!local_operation(br#"{"op":"payment_plan"}"#));
        assert!(!local_operation(br#"{"op":"sync_once","use_cached":true}"#));
        // The read-only pre-load is a supported node operation (an unknown op would say "Unsupported").
        let warm=run_on_node_thread(br#"{"op":"payment_prefetch"}"#.to_vec());
        assert_ne!(warm["error"],"Unsupported node operation");
        assert_eq!(run_on_node_thread(b"not json".to_vec())["ok"],false);
    }
}
