//! Public-address balance discovery with slot proofs anchored to the mobile node.
//! Slot proof validation adapted from the pinned Paramo1d mobile_wallet.rs (Apache-2.0).
//! No seed or secret is accepted. Discovery completeness is not proven.
use anyhow::{ensure,Context,Result};
use serde::{Deserialize,Serialize};
use serde_json::{json,Value};
use noid_chain::{fri_state::SlotValue,BlockHeader};
use noid_core::Block128;
use noid_poseidon2b::primitives::Address;
use std::{collections::{BTreeMap,BTreeSet},fs::{self,File},io::Write,path::Path};
/// The public Parano1d node: always included, tried after the Parano1d World node and any backups.
pub const PUBLIC_RPC:&str="https://chat.parano1d.org/chain";
/// Our own node's read-only chain interface, tried first (1 Dec): the public wallet interface now answers getTx and
/// getBlock with null for confirmed transactions, so receipts could never be checked. Until our endpoint is live it
/// answers 405 at once and the public node is used as before. Every answer is still verified on this phone.
pub const PRIMARY_RPC:Option<&str>=Some("https://parano1dworld.com/api/chain-rpc");
/// Backup node endpoints chosen in Settings → Network, tried after the Parano1d World node and before the public one.
static EXTRA_RPC:std::sync::RwLock<Vec<String>>=std::sync::RwLock::new(Vec::new());
/// Accepts at most three extra https endpoints; anything else is ignored.
pub fn set_extra_endpoints(value:&Value){
    let list:Vec<String>=value.as_array().map(|items|items.iter().filter_map(Value::as_str)
        .filter(|url|url.starts_with("https://")&&url.len()<=200&&*url!=PUBLIC_RPC&&Some(*url)!=PRIMARY_RPC).map(str::to_owned).take(3).collect()).unwrap_or_default();
    if let Ok(mut saved)=EXTRA_RPC.write(){*saved=list;}
}
/// Node endpoints in failover order: the Parano1d World node, the person's backups, then the public node.
/// If none answers, wallet reads fall back to mainnet peers (see `snapshot`); Parano1d mode uses peers only.
pub fn endpoints()->Vec<String>{
    let mut list:Vec<String>=PRIMARY_RPC.map(str::to_owned).into_iter().collect();
    if let Ok(saved)=EXTRA_RPC.read(){list.extend(saved.iter().cloned());}
    list.push(PUBLIC_RPC.to_owned());
    list
}
/// Opens the first endpoint that answers the given read. Results are still checked by the caller.
#[allow(dead_code)]
fn first_answer(method:&str,params:Value)->Result<(paramo1d::rpc::Rpc,Value)>{
    let mut last=None;
    for endpoint in endpoints(){
        match paramo1d::rpc::Rpc::new(&endpoint).and_then(|mut rpc|rpc.call(method,params.clone()).map(|v|(rpc,v))){
            Ok(pair)=>return Ok(pair),
            Err(error)=>last=Some(error),
        }
    }
    Err(last.unwrap_or_else(||anyhow::anyhow!("No node endpoint answered")))
}
/// The slot numbers one endpoint lists for an owner (no proofs; used only for the cross-check below).
fn listed_slots(endpoint:&str,owner:&str)->Result<BTreeSet<u32>>{
    let mut rpc=paramo1d::rpc::Rpc::new(endpoint)?;
    let discovered:Vec<Slot>=serde_json::from_value(rpc.call("getSlotsByOwner",json!([owner]))?)?;
    ensure!(discovered.len()<=4096,"Wallet discovery exceeds the mobile limit");
    let mut indices=BTreeSet::new();
    for slot in &discovered {
        ensure!(!slot.empty && slot.owner==owner && indices.insert(slot.slot_index),"Invalid or repeated owner discovery slot");
    }
    Ok(indices)
}
/// Build 230 (Fast mode): asks a second, independent source (the public Parano1d node) which coins this wallet has and
/// compares them with the first node that answers. The phone already verifies every coin it is shown; this catches a
/// node that leaves coins out. Read-only, no proofs or keys. A difference is re-checked once, because a new block
/// between the two reads can change the list.
pub fn crosscheck(args:&Value)->Result<Value>{
    let owner=args["owner"].as_str().context("Missing wallet address")?;
    let address=Address::parse(owner).map_err(|_|anyhow::anyhow!("Invalid wallet address"))?;
    ensure!(address.to_bech32()==owner,"Noncanonical wallet address");
    let primary=endpoints().into_iter().filter(|e|e!=PUBLIC_RPC)
        .find_map(|e|listed_slots(&e,owner).ok().map(|slots|(e,slots)));
    let Some((source,first))=primary else{return Ok(json!({"checked":false,"reason":"Our node didn't answer"}));};
    let Ok(second)=listed_slots(PUBLIC_RPC,owner) else{return Ok(json!({"checked":false,"reason":"The public node didn't answer"}));};
    let (first,second)=if first==second {(first,second)} else {
        std::thread::sleep(std::time::Duration::from_secs(5));
        (listed_slots(&source,owner).unwrap_or(first),listed_slots(PUBLIC_RPC,owner).unwrap_or(second))
    };
    let missing=second.difference(&first).count();
    let extra=first.difference(&second).count();
    Ok(json!({"checked":true,"agree":missing==0&&extra==0,"coins":first.len(),"missing_from_primary":missing,"extra_in_primary":extra}))
}
/// Coins, output hints and their proofs from one endpoint, all or nothing.
pub(crate) fn discover_with(endpoint:&str,requested:&str,with_outputs:bool)->Result<(Vec<Slot>,Vec<Proof>)>{
    let mut rpc=paramo1d::rpc::Rpc::new(endpoint)?;
    let discovered:Vec<Slot>=serde_json::from_value(rpc.call("getSlotsByOwner",json!([requested]))?)?;
    ensure!(discovered.len()<=4096,"Wallet discovery exceeds the mobile limit");
    let mut indices=BTreeSet::new();
    for slot in &discovered {
        ensure!(!slot.empty && slot.owner==requested && indices.insert(slot.slot_index),"Invalid or repeated owner discovery slot");
    }
    if with_outputs {
        let hints:Vec<u32>=serde_json::from_value(rpc.call("getSlotHints",json!([8]))?)?;
        ensure!(hints.len()<=8,"Too many output hints");indices.extend(hints);
    }
    let indices:Vec<_>=indices.into_iter().collect();
    let mut proofs:Vec<Proof>=Vec::new();
    for chunk in indices.chunks(8) {
        let proof:Proof=serde_json::from_value(rpc.call("getSlotProof",json!([chunk]))?)?;
        ensure!(proof.slots.iter().map(|s|s.slot_index).collect::<Vec<_>>()==chunk,"Proof substituted requested slot indices");
        if let Some(first)=proofs.first() {
            ensure!(proof.height==first.height && proof.block_hash==first.block_hash && proof.state_root==first.state_root,"State changed during balance discovery; retry");
        }
        proofs.push(proof);
    }
    Ok((discovered,proofs))
}
/// Prefix of a wallet_balance error caused by chain synchronization itself.
pub const SYNC_FAILURE_PREFIX:&str="Chain sync failed: ";
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Slot {
    pub(crate) slot_index: u32,
    pub(crate) value: u64,
    pub(crate) creation_id: u64,
    pub(crate) owner: String,
    pub(crate) empty: bool,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Proof {
    pub(crate) height: u64,
    pub(crate) block_hash: String,
    pub(crate) state_root: String,
    pub(crate) log_slots: u32,
    pub(crate) slots: Vec<Slot>,
    pub(crate) siblings: Vec<String>,
}
fn verify_proof(header: &BlockHeader, proof: &Proof) -> Result<BTreeMap<u32, SlotValue>> {
    ensure!(header.log_slots <= 32, "Unsupported State depth");
    ensure!(
        proof.height == header.height
            && proof.block_hash == hex::encode(noid_chain::block_header::block_id(header))
            && proof.state_root == hex::encode(header.state_root)
            && proof.log_slots == header.log_slots,
        "State advanced; synchronize and retry"
    );
    ensure!(
        !proof.slots.is_empty()
            && proof.slots.len() <= 128
            && proof
                .slots
                .windows(2)
                .all(|p| p[0].slot_index < p[1].slot_index),
        "Invalid slot proof order"
    );
    let mut values = BTreeMap::new();
    for slot in &proof.slots {
        ensure!(
            u64::from(slot.slot_index) < (1u64 << header.log_slots),
            "Slot outside State"
        );
        let value = if slot.empty {
            ensure!(
                slot.value == 0 && slot.creation_id == 0 && slot.owner.is_empty(),
                "Invalid empty slot"
            );
            SlotValue::EMPTY
        } else {
            let owner = Address::parse(&slot.owner)
                .map_err(|e| anyhow::anyhow!("Invalid slot owner: {e}"))?;
            ensure!(slot.creation_id > 0, "Invalid slot incarnation");
            SlotValue {
                value: Block128(u128::from(slot.value) | (u128::from(slot.creation_id) << 64)),
                owner_hi: Block128(u128::from_le_bytes(owner.0[..16].try_into().unwrap())),
                owner_lo: Block128(u128::from_le_bytes(owner.0[16..].try_into().unwrap())),
            }
        };
        values.insert(slot.slot_index, value);
    }
    let indices = values.keys().copied().collect::<Vec<_>>();
    let leaves = values
        .values()
        .copied()
        .map(noid_chain::exact_state_hash::slot_leaf_hash)
        .collect::<Vec<_>>();
    let siblings = proof
        .siblings
        .iter()
        .map(|s| paramo1d_courier::decode_array::<32>(s))
        .collect::<Result<Vec<_>>>()?;
    let root =
        noid_chain::sparse_merkle::reconstruct_root(&indices, &leaves, &siblings, header.log_slots)
            .map_err(|e| anyhow::anyhow!("Slot proof rejected: {e}"))?;
    ensure!(root == header.state_root, "Slot proof root mismatch");
    Ok(values)
}
/// Mesh refresh: the same proof checks as saved wallet data (each proof against its verified header's State root).
pub(crate) fn checked_values(header:&BlockHeader,proofs:&[Proof])->Result<BTreeMap<u32,SlotValue>> {cached_values(header,proofs)}
pub(crate) fn owner_of(value:SlotValue)->Address {owner(value)}
fn cached_values(header:&BlockHeader,proofs:&[Proof])->Result<BTreeMap<u32,SlotValue>> {
    ensure!(!proofs.is_empty() && proofs.len()<=513,"No bounded saved wallet proofs");
    let mut values=BTreeMap::new();
    for proof in proofs {
        for (index,value) in verify_proof(header,proof)? {
            ensure!(values.insert(index,value).is_none(),"Repeated saved proof slot");
        }
    }
    Ok(values)
}
fn owner(value: SlotValue) -> Address {
    let mut a = [0u8; 32];
    a[..16].copy_from_slice(&value.owner_hi.0.to_le_bytes());
    a[16..].copy_from_slice(&value.owner_lo.0.to_le_bytes());
    Address(a)
}

/// Proven state of a payment's input coins at a verified height at or after `min_height` (build 228).
/// `true` at position i means input i (slot, creation id) is still an unspent coin of `owner`.
/// Source: one endpoint's slot proof for exactly those slots, else this phone's own peer wallet view, which is
/// complete for the owner (built from the whole State and advanced only through checked blocks). Either is checked
/// against this phone's verified headers; an endpoint can only fail this check, never change its answer.
pub fn inputs_unspent(args:&Value,owner_text:&str,inputs:&[(u32,u64)],min_height:u64)->Result<(u64,Vec<bool>)>{
    ensure!(!inputs.is_empty() && inputs.len()<=504,"Payment input count outside limits");
    let address=Address::parse(owner_text).map_err(|_|anyhow::anyhow!("Invalid wallet address"))?;
    ensure!(address.to_bech32()==owner_text,"Noncanonical wallet address");
    let directory=Path::new(args["data_dir"].as_str().context("Missing device node directory")?);
    let artifacts=args["artifacts"].as_str().context("Missing verification parameters")?;
    let check=|values:&BTreeMap<u32,SlotValue>|->Vec<bool>{
        inputs.iter().map(|(slot,creation)|values.get(slot).is_some_and(|v|!v.is_empty() && v.creation_id()==*creation && owner(*v)==address)).collect()
    };
    let sync=||->Result<()>{
        let request=serde_json::to_vec(&json!({"op":"sync_once","artifacts":artifacts,"data_dir":directory}))?;
        let sync=paramo1d::courier_api::execute(&request);
        ensure!(sync["ok"]==true,"{}{}",SYNC_FAILURE_PREFIX,sync["error"].as_str().unwrap_or("Device node synchronization failed"));
        Ok(())
    };
    if args["paranoid_mode"].as_bool()!=Some(true) {
        let mut indices:Vec<u32>=inputs.iter().map(|(slot,_)|*slot).collect();
        indices.sort_unstable();indices.dedup();
        // iOS 236: a payment with many coins (Combine coins) needs several proof requests; a new block between them used to
        // fail the whole check ("State changed"). Each endpoint now gets a second try for that case only.
        for endpoint in endpoints() {
          for retry in 0..2 {
            let attempt=(||->Result<(u64,Vec<bool>)>{
                let mut rpc=paramo1d::rpc::Rpc::new(&endpoint)?;
                let mut proofs:Vec<Proof>=Vec::new();
                for chunk in indices.chunks(8) {
                    let proof:Proof=serde_json::from_value(rpc.call("getSlotProof",json!([chunk]))?)?;
                    ensure!(proof.slots.iter().map(|s|s.slot_index).collect::<Vec<_>>()==chunk,"Proof substituted requested slot indices");
                    if let Some(first)=proofs.first() {
                        ensure!(proof.height==first.height && proof.block_hash==first.block_hash && proof.state_root==first.state_root,"State changed during the coin check; retry");
                    }
                    proofs.push(proof);
                }
                let at=proofs.first().map(|p|p.height).context("No coin proof")?;
                ensure!(at>=min_height,"Coin proof is older than the payment window");
                let header={
                    let read=||->Result<BlockHeader>{
                        let bundle=paramo1d::courier_api::accepted_bundle(directory)?;
                        let mut headers=File::open(bundle.join("headers.bin"))?;
                        paramo1d::headers::read_header(&mut headers,at)
                    };
                    // The endpoint can be a few blocks ahead of this phone: verify forward once, then read again.
                    match read() { Ok(header)=>header, Err(_)=>{sync()?;read()?} }
                };
                let mut values=BTreeMap::new();
                for proof in &proofs { values.extend(verify_proof(&header,proof)?); }
                Ok((at,check(&values)))
            })();
            match attempt {
                Ok(found)=>return Ok(found),
                Err(error) if retry==0 && error.to_string().contains("State changed during the coin check")=>continue,
                Err(_)=>break,
            }
          }
        }
    }
    // A background check in Fast mode never starts a full peer download; it simply tries again later.
    ensure!(args["allow_peers"].as_bool()!=Some(false) || args["paranoid_mode"].as_bool()==Some(true),"No node could prove these coins right now; retry later");
    let (header,slots)=paramo1d::peer_wallet_slots(args,address)?;
    let bundle=paramo1d::courier_api::accepted_bundle(directory)?;
    let mut headers=File::open(bundle.join("headers.bin"))?;
    ensure!(paramo1d::headers::read_header(&mut headers,header.height)?==header,"P2P wallet data is not on the verified chain");
    ensure!(header.height>=min_height,"P2P wallet data is older than the payment window; retry");
    Ok((header.height,check(&slots)))
}

pub struct Snapshot {pub header:BlockHeader,pub proof_height:Option<u64>,pub slots:BTreeMap<u32,SlotValue>,pub verified:Value,pub native_state:Value,pub native_state_error:Value,pub owner:Address,pub anchor:BlockHeader}
/// Peers mode: the last verified peer wallet view (coins plus spare empty slots), saved
/// next to the verified chain so offline (Bluetooth) payments can still be planned.
pub(crate) fn save_peer_view(directory:&Path,owner:&str,header:&BlockHeader,values:&BTreeMap<u32,SlotValue>)->Result<()> {
    ensure!(values.len()<=4096+32,"Peer wallet view exceeds the mobile limit");
    let slots:Vec<Value>=values.iter().map(|(i,v)|json!([i,format!("{:032x}",v.value.0),format!("{:032x}",v.owner_hi.0),format!("{:032x}",v.owner_lo.0)])).collect();
    let encoded=serde_json::to_vec(&json!({"version":1,"owner":owner,"height":header.height,
        "block_hash":hex::encode(noid_chain::block_header::block_id(header)),"slots":slots}))?;
    let path=directory.join(format!("peer-wallet-{owner}.json"));
    let temp=path.with_extension("next");
    let mut file=File::create(&temp)?;file.write_all(&encoded)?;file.sync_all()?;
    fs::rename(temp,path)?;File::open(directory)?.sync_all()?;
    Ok(())
}
fn load_peer_view(directory:&Path,owner:&str,headers:&mut File)->Result<(u64,BTreeMap<u32,SlotValue>)> {
    let bytes=paramo1d::artifacts::read_bounded(&directory.join(format!("peer-wallet-{owner}.json")),2*1024*1024)
        .context("No saved peer wallet yet. Connect once in Peers mode before paying offline")?;
    let cache:Value=serde_json::from_slice(&bytes)?;
    ensure!(cache["version"]==1 && cache["owner"]==owner,"Saved wallet identity mismatch");
    let height=cache["height"].as_u64().context("Saved wallet height")?;
    let header=paramo1d::headers::read_header(headers,height)?;
    ensure!(cache["block_hash"].as_str()==Some(hex::encode(noid_chain::block_header::block_id(&header)).as_str()),
        "Saved peer wallet is not on this phone's verified chain; reconnect to refresh");
    let rows=cache["slots"].as_array().context("Saved wallet slots")?;
    ensure!(rows.len()<=4096+32,"Saved wallet exceeds the mobile limit");
    let word=|v:&Value|->Result<Block128>{Ok(Block128(u128::from_str_radix(v.as_str().context("Saved slot")?,16)?))};
    let mut values=BTreeMap::new();
    for row in rows {
        let index=u32::try_from(row[0].as_u64().context("Saved slot index")?)?;
        ensure!(u64::from(index)<(1u64<<header.log_slots),"Saved slot index outside State");
        let value=SlotValue{value:word(&row[1])?,owner_hi:word(&row[2])?,owner_lo:word(&row[3])?};
        let address=Address::parse(owner).map_err(|_|anyhow::anyhow!("Invalid wallet address"))?;
        ensure!(value==SlotValue::EMPTY || self::owner(value)==address,"Saved wallet holds another owner's coin");
        ensure!(values.insert(index,value).is_none(),"Repeated saved slot");
    }
    Ok((height,values))
}
pub fn snapshot(args:&Value,with_outputs:bool)->Result<Snapshot> {
    let requested=args["owner"].as_str().context("Missing wallet address")?;
    let address=Address::parse(requested).map_err(|_|anyhow::anyhow!("Invalid wallet address"))?;
    ensure!(address.to_bech32()==requested,"Noncanonical wallet address");
    let directory=Path::new(args["data_dir"].as_str().context("Missing device node directory")?);
    let artifacts=args["artifacts"].as_str().context("Missing verification parameters")?;
    let paranoid=args["paranoid_mode"].as_bool()==Some(true);
    if args["use_cached"].as_bool()==Some(true) {
        // Offline planning from the last verified wallet data (endpoint proofs, or in
        // Peers mode the last peer wallet view this phone verified and saved).
        let bundle=paramo1d::courier_api::accepted_bundle(directory)?;
        let verified=paramo1d::verify_bundle_reusing(Path::new(artifacts),&bundle)?;
        let mut headers=File::open(bundle.join("headers.bin"))?;
        let tip=paramo1d::headers::read_header(&mut headers,verified.height())?;
        ensure!(hex::encode(noid_chain::block_header::block_id(&tip))==verified.block_hash().to_string(),"Saved boundary changed");
        let epoch=noid_chain::consensus::tx_epoch_anchor_height_for_child(tip.height.checked_add(1).context("Height overflow")?);
        let anchor=paramo1d::headers::read_header(&mut headers,epoch)?;
        let (at,values)=if paranoid {
            load_peer_view(directory,requested,&mut headers)?
        } else {
            let bytes=paramo1d::artifacts::read_bounded(&directory.join(format!("wallet-{}.json",address.to_bech32())),8*1024*1024)?;
            let cache:Value=serde_json::from_slice(&bytes)?;
            ensure!(cache["version"]==1 && cache["owner"]==requested,"Saved wallet identity mismatch");
            let proofs:Vec<Proof>=serde_json::from_value(cache["proofs"].clone())?;
            ensure!(!proofs.is_empty() && proofs.len()<=513,"No bounded saved wallet proofs");
            let at=proofs[0].height;
            ensure!(at<=tip.height,"Saved wallet proofs are ahead of this phone's chain");
            let header=paramo1d::headers::read_header(&mut headers,at)?;
            (at,cached_values(&header,&proofs)?)
        };
        ensure!(at<=tip.height && at>=epoch,"This phone's saved balance is from an earlier payment period, so this payment can't be signed offline yet. Go online for a moment, or refresh through a nearby phone; after that you can send offline again.");
        return Ok(Snapshot{header:tip,proof_height:Some(at),slots:values,verified:serde_json::to_value(verified)?,native_state:Value::Null,native_state_error:Value::Null,owner:address,anchor});
    }
    // Endpoint mode: the first node that answers (the Parano1d World node, backups, then the public node).
    // If none answers, fall back to mainnet peers below; the phone verifies either way.
    // Each endpoint must answer the whole discovery (coins, output hints and their proofs). One that lists coins
    // but can't prove them (our own node answers getSlotProof "Method not found") is skipped for the next; if none
    // can, the phone falls back to mainnet peers below. Every proof is still checked against this phone's headers.
    let found=if paranoid {None} else {endpoints().into_iter().find_map(|endpoint|discover_with(&endpoint,requested,with_outputs).ok())};
    let endpoint_answer=found.as_ref().map(|_|());
    // Payment planning (with_outputs) also uses this path: the peer wallet view holds the
    // owner's coins plus spare empty slots for outputs, each checked against the header.
    if endpoint_answer.is_none() {
        let sync_request=serde_json::to_vec(&json!({"op":"sync_once","artifacts":artifacts,"data_dir":directory}))?;
        let mut sync=paramo1d::courier_api::execute(&sync_request);
        ensure!(sync["ok"]==true,"{}{}",SYNC_FAILURE_PREFIX,sync["error"].as_str().unwrap_or("Device node synchronization failed"));
        let (mut proof_header,mut slots)=paramo1d::peer_wallet_slots(args,address)?;
        let mut height=sync["result"]["verified"]["height"].as_u64().context("Missing verified height")?;
        if proof_header.height>height {
            // A peer answered from a block this phone has not verified yet: verify forward once.
            sync=paramo1d::courier_api::execute(&sync_request);
            ensure!(sync["ok"]==true,"{}{}",SYNC_FAILURE_PREFIX,sync["error"].as_str().unwrap_or("Device node synchronization failed"));
            height=sync["result"]["verified"]["height"].as_u64().context("Missing verified height")?;
            if proof_header.height>height { (proof_header,slots)=paramo1d::peer_wallet_slots(args,address)?; }
        }
        let verified=sync["result"]["verified"].clone();
        let bundle=paramo1d::courier_api::accepted_bundle(directory)?;
        let mut headers=File::open(bundle.join("headers.bin"))?;
        let tip=paramo1d::headers::read_header(&mut headers,height)?;
        ensure!(Some(hex::encode(noid_chain::block_header::block_id(&tip)).as_str())==verified["block_hash"].as_str(),"Accepted node boundary changed; retry");
        ensure!(proof_header.height<=height,"P2P wallet data is ahead of local verification; retry");
        let checked=paramo1d::headers::read_header(&mut headers,proof_header.height)?;
        ensure!(checked==proof_header,"P2P wallet data is not on the verified chain");
        let epoch=noid_chain::consensus::tx_epoch_anchor_height_for_child(height+1);
        ensure!(proof_header.height>=epoch,"P2P wallet data belongs to a previous payment epoch; retry");
        let anchor=paramo1d::headers::read_header(&mut headers,epoch)?;
        let values:BTreeMap<u32,SlotValue>=slots.into_iter()
            .filter(|(_,value)|(with_outputs && *value==SlotValue::EMPTY) || (*value!=SlotValue::EMPTY && owner(*value)==address)).collect();
        if with_outputs { save_peer_view(directory,requested,&proof_header,&values)?; }
        return Ok(Snapshot{header:tip,proof_height:Some(proof_header.height),slots:values,verified,native_state:sync["result"]["native_state"].clone(),native_state_error:sync["result"]["native_state_error"].clone(),owner:address,anchor});
    }
    let (discovered,proofs)=found.context("No node endpoint answered")?;
    let sync=paramo1d::courier_api::execute(&serde_json::to_vec(&json!({"op":"sync_once","artifacts":artifacts,"data_dir":directory}))?);
    // Stable prefix: the app must not repeat a failed chain sync as a
    // "balance only" fallback (see App/NodeRefresh.swift SYNC_FAILURE_PREFIX).
    ensure!(sync["ok"]==true,"{}{}",SYNC_FAILURE_PREFIX,sync["error"].as_str().unwrap_or("Device node synchronization failed"));
    let verified=&sync["result"]["verified"];
    let height=verified["height"].as_u64().context("Missing verified height")?;
    let bundle=paramo1d::courier_api::accepted_bundle(directory)?;
    let mut headers=File::open(bundle.join("headers.bin"))?;
    let tip=paramo1d::headers::read_header(&mut headers,height)?;
    ensure!(Some(hex::encode(noid_chain::block_header::block_id(&tip)).as_str())==verified["block_hash"].as_str(),"Accepted node boundary changed; retry");
    let proof_height=proofs.first().map(|p|p.height);
    let mut values=BTreeMap::new();
    if let Some(at)=proof_height {
        ensure!(at<=height,"Balance proof is ahead of local verification; retry");
        let header=paramo1d::headers::read_header(&mut headers,at)?;
        for proof in &proofs {
            values.extend(verify_proof(&header,proof)?);
        }
    }
    // Every discovery entry must still resolve to a live coin owned by this address.
    for slot in discovered {
        let checked=values.get(&slot.slot_index).context("Missing discovered coin proof")?;
        ensure!(*checked!=SlotValue::EMPTY && owner(*checked)==address,"Discovered coin changed owner; retry");
    }
    let epoch=noid_chain::consensus::tx_epoch_anchor_height_for_child(height+1);
    if let Some(at)=proof_height {
        ensure!(at>=epoch,"Wallet proof belongs to a previous payment epoch; refresh and retry");
    }
    let anchor=paramo1d::headers::read_header(&mut headers,epoch)?;
    if with_outputs && !proofs.is_empty() {
        let encoded=serde_json::to_vec(&json!({"version":1,"owner":requested,"proofs":proofs}))?;
        ensure!(encoded.len()<=8*1024*1024,"Saved wallet proofs exceed limit");
        let path=directory.join(format!("wallet-{}.json",address.to_bech32()));
        let temp=path.with_extension("next");
        let mut file=File::create(&temp)?;file.write_all(&encoded)?;file.sync_all()?;
        fs::rename(temp,path)?;File::open(directory)?.sync_all()?;
    }
    Ok(Snapshot{header:tip,proof_height,slots:values,verified:verified.clone(),native_state:sync["result"]["native_state"].clone(),native_state_error:sync["result"]["native_state_error"].clone(),owner:address,anchor})
}
/// iOS 236 (owner: "make wallets sync and verify in sync even when just one is open"): the verified NOID balance of
/// another of the person's wallets, without a new chain check. A node lists that wallet's coins with proofs; every
/// proof is checked against a header this phone already fully verified in this process. If the phone has no verified
/// chain in memory, or the proof is from a block the phone hasn't verified yet, it fails and is tried again after the
/// next chain check. Fast mode only (in Parano1d mode each wallet is read on its own over peers).
pub fn light(args:&Value)->Result<Value> {
    ensure!(args["paranoid_mode"].as_bool()!=Some(true),"Not used in Parano1d mode");
    let requested=args["owner"].as_str().context("Missing wallet address")?;
    let address=Address::parse(requested).map_err(|_|anyhow::anyhow!("Invalid wallet address"))?;
    ensure!(address.to_bech32()==requested,"Noncanonical wallet address");
    let directory=Path::new(args["data_dir"].as_str().context("Missing device node directory")?);
    let bundle=paramo1d::courier_api::accepted_bundle(directory)?;
    let verified=paramo1d::verified_in_process(&bundle).context("No verified chain in memory yet")?;
    // iOS 237: the same proofs a payment plan needs (the wallet's coins plus a few spare output slots) are fetched and,
    // once verified below, saved, so Review is instant right after switching to this wallet.
    let (endpoint,(discovered,proofs))=endpoints().into_iter().find_map(|endpoint|discover_with(&endpoint,requested,true).ok().map(|found|(endpoint,found))).context("No node endpoint answered")?;
    let none_listed=discovered.is_empty();
    let at=proofs.first().map(|p|p.height).context("No coins to prove")?;
    ensure!(at<=verified.height(),"Balance proof is ahead of local verification; retry");
    let mut headers=File::open(bundle.join("headers.bin"))?;
    let tip=paramo1d::headers::read_header(&mut headers,verified.height())?;
    ensure!(hex::encode(noid_chain::block_header::block_id(&tip))==verified.block_hash(),"Accepted node boundary changed; retry");
    let header=paramo1d::headers::read_header(&mut headers,at)?;
    let mut values=BTreeMap::new();
    for proof in &proofs { values.extend(verify_proof(&header,proof)?); }
    for slot in discovered {
        let checked=values.get(&slot.slot_index).context("Missing discovered coin proof")?;
        ensure!(*checked!=SlotValue::EMPTY && owner(*checked)==address,"Discovered coin changed owner; retry");
    }
    // iOS 143 (owner 24 Dec: an emptied wallet kept showing its old balance): a wallet with no coins listed is reported
    // as 0 only after (1) every coin this phone last proved for it is proven, at this same verified block, to be spent
    // or owned by someone else, and (2) no other source lists a coin for it. A node can't hide a coin the phone knew.
    if none_listed {
        for other in endpoints().into_iter().filter(|e|*e!=endpoint) {
            if let Ok(listed)=listed_slots(&other,requested) { ensure!(listed.is_empty(),"Sources disagree about this wallet's coins; retry"); }
        }
        if let Some((saved_height,indices))=formerly_owned(directory,requested) {
            ensure!(at>=saved_height,"Balance proof is older than this wallet's saved coins; retry");
            let first=proofs.first().context("No coins to prove")?;
            let mut rpc=paramo1d::rpc::Rpc::new(&endpoint)?;
            for chunk in indices.chunks(8) {
                let proof:Proof=serde_json::from_value(rpc.call("getSlotProof",json!([chunk]))?)?;
                ensure!(proof.slots.iter().map(|s|s.slot_index).collect::<Vec<_>>()==chunk,"Proof substituted requested slot indices");
                ensure!(proof.height==first.height && proof.block_hash==first.block_hash && proof.state_root==first.state_root,"State changed during the empty-wallet check; retry");
                ensure!(all_gone(&verify_proof(&header,&proof)?,address),"A coin of this wallet was left out; retry");
            }
        }
    }
    // The saved chain must still be the verified one after the reads.
    ensure!(paramo1d::verified_in_process(&bundle).is_some(),"Verified chain changed during the check; retry");
    // Saved exactly as the full balance check saves them; a plan re-verifies them against this phone's headers when used.
    let encoded=serde_json::to_vec(&json!({"version":1,"owner":requested,"proofs":proofs}))?;
    if encoded.len()<=8*1024*1024 {
        let path=directory.join(format!("wallet-{}.json",address.to_bech32()));
        let temp=path.with_extension("next");
        let saved=(||->Result<()>{let mut file=File::create(&temp)?;file.write_all(&encoded)?;file.sync_all()?;fs::rename(&temp,&path)?;Ok(())})();
        if saved.is_err() {let _=fs::remove_file(&temp);}
    }
    let total=values.values().filter(|v| owner(**v)==address && noid_tx::native_assets::native_sequence(v.creation_id()).is_err()).try_fold(0u64,|n,v|n.checked_add(v.amount())).context("Balance overflow")?;
    Ok(json!({"owner":address.to_bech32(),"amount_micronoid":total.to_string(),"balance_height":at,
        "block_hash":hex::encode(noid_chain::block_header::block_id(&header)),"proofs_verified":true,"none_listed":none_listed}))
}
/// The coins this phone last proved for a wallet (from its saved proofs): the block they were proved at and their
/// slot numbers. None when nothing is saved or no saved slot was a coin of this wallet.
fn formerly_owned(directory:&Path,requested:&str)->Option<(u64,Vec<u32>)> {
    let bytes=fs::read(directory.join(format!("wallet-{requested}.json"))).ok()?;
    if bytes.len()>8*1024*1024 {return None;}
    let saved:Value=serde_json::from_slice(&bytes).ok()?;
    if saved["owner"].as_str()!=Some(requested) {return None;}
    let proofs:Vec<Proof>=serde_json::from_value(saved["proofs"].clone()).ok()?;
    let height=proofs.first()?.height;
    let indices:BTreeSet<u32>=proofs.iter().flat_map(|p|p.slots.iter()).filter(|s|!s.empty && s.owner==requested).map(|s|s.slot_index).collect();
    if indices.is_empty() || indices.len()>4096 {return None;}
    Some((height,indices.into_iter().collect()))
}
/// True when none of these proven slots is a coin of `address` any more.
fn all_gone(values:&BTreeMap<u32,SlotValue>,address:Address)->bool {
    values.values().all(|v|*v==SlotValue::EMPTY || owner(*v)!=address)
}
pub fn run(args:&Value)->Result<Value> {
    // Paranoid mode reads the balance over P2P; payment planning still saves endpoint proofs.
    let snapshot=snapshot(args,args["paranoid_mode"].as_bool()!=Some(true))?;
    let total=snapshot.slots.values().filter(|v| owner(**v)==snapshot.owner && noid_tx::native_assets::native_sequence(v.creation_id()).is_err()).try_fold(0u64,|n,v|n.checked_add(v.amount())).context("Balance overflow")?;
    // iOS 237 (owner's recording: Home said 19.99 available but Max sent 15): the wallet's own verified coins, so the app
    // can show exactly what can be sent now (coins a pending payment is using, and its change, can't be spent yet).
    let coins:Vec<Value>=snapshot.slots.iter().filter(|(_,v)| owner(**v)==snapshot.owner && noid_tx::native_assets::native_sequence(v.creation_id()).is_err()).take(4096).map(|(index,v)|json!([index,v.amount().to_string()])).collect();
    Ok(json!({"coins":coins,"owner":snapshot.owner.to_bech32(),"amount_micronoid":total.to_string(),"balance_height":snapshot.proof_height,"verified":snapshot.verified,"native_state":snapshot.native_state,"native_state_error":snapshot.native_state_error,"discovered_slots":snapshot.slots.len(),"discovery_complete":false,"proofs_verified":snapshot.proof_height.is_some()}))
}

#[cfg(test)] mod tests {
 use super::*;
 fn fixture()->(BlockHeader,Proof) {
    let mut header=noid_chain::consensus::genesis::genesis_header();header.log_slots=1;
    let leaves=vec![noid_chain::exact_state_hash::slot_leaf_hash(SlotValue::EMPTY);2];
    header.state_root=noid_chain::sparse_merkle::reconstruct_root(&[0,1],&leaves,&[],1).unwrap();
    let proof=Proof{height:header.height,block_hash:hex::encode(noid_chain::block_header::block_id(&header)),state_root:hex::encode(header.state_root),log_slots:1,slots:vec![Slot{slot_index:0,value:0,creation_id:0,owner:String::new(),empty:true},Slot{slot_index:1,value:0,creation_id:0,owner:String::new(),empty:true}],siblings:vec![]};
    (header,proof)
 }
 #[test] fn cached_proofs_reject_duplicate_pages_and_mixed_boundaries(){let(h,p)=fixture();assert!(cached_values(&h,&[p.clone()]).is_ok());assert!(cached_values(&h,&[p.clone(),p.clone()]).is_err());let mut altered=p.clone();altered.height+=1;assert!(cached_values(&h,&[altered]).is_err());assert!(cached_values(&h,&[]).is_err());}
 #[test] fn authenticates_exact_state_leaves(){let(h,p)=fixture();assert_eq!(verify_proof(&h,&p).unwrap().len(),2);}
 #[test] fn rejects_state_hash_height_and_slot_substitution(){let(h,mut p)=fixture();p.height+=1;assert!(verify_proof(&h,&p).is_err());let(_,mut p)=fixture();p.block_hash="00".repeat(32);assert!(verify_proof(&h,&p).is_err());let(_,mut p)=fixture();p.slots[0].value=1;assert!(verify_proof(&h,&p).is_err());}
 #[test] fn emptied_wallet_needs_its_known_coins_proven_gone(){
    let dir=std::env::temp_dir().join(format!("paranoid-emptied-{}",std::process::id()));let _=fs::remove_dir_all(&dir);fs::create_dir_all(&dir).unwrap();
    let me="o1me";
    assert!(formerly_owned(&dir,me).is_none());
    let (_,mut p)=fixture();p.height=7;p.slots[1]=Slot{slot_index:1,value:5,creation_id:9,owner:me.into(),empty:false};
    fs::write(dir.join(format!("wallet-{me}.json")),serde_json::to_vec(&json!({"version":1,"owner":me,"proofs":[p]})).unwrap()).unwrap();
    assert_eq!(formerly_owned(&dir,me),Some((7,vec![1])));
    assert!(formerly_owned(&dir,"o1other").is_none());
    let (h,empty)=fixture();
    assert!(all_gone(&verify_proof(&h,&empty).unwrap(),Address([7u8;32])));
    let mut mine=SlotValue::EMPTY;mine.owner_hi.0=1;
    let held:BTreeMap<u32,SlotValue>=[(0u32,mine)].into_iter().collect();
    assert!(!all_gone(&held,owner(mine)));assert!(all_gone(&held,Address([9u8;32])));
    let _=fs::remove_dir_all(&dir);
 }
 #[test] fn sync_failure_prefix_is_stable_for_the_app(){assert_eq!(SYNC_FAILURE_PREFIX,"Chain sync failed: ");}
 #[test] fn rejects_duplicate_indices_and_false_state_roots(){let(h,mut p)=fixture();p.slots[1].slot_index=0;assert!(verify_proof(&h,&p).is_err());let(_,mut p)=fixture();p.state_root="ff".repeat(32);assert!(verify_proof(&h,&p).is_err());}
}
