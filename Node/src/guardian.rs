//! Guardian Vault on the device node: reads a vault's coin with a proof this phone checks, finds the
//! transaction that spent it, and sends signed vault calls. No secrets.
use anyhow::{ensure,Context,Result};
use serde_json::{json,Value};
use noid_chain::fri_state::SlotValue;
use noid_tx::experimental_object::ObjectIntent;
use std::path::Path;

fn hex32(v:&Value,name:&str)->Result<String>{let s=v[name].as_str().with_context(||format!("Missing {name}"))?;paramo1d_courier::decode_array::<32>(s)?;Ok(s.to_owned())}

/// `{op:"guardian_chain", owner, mempool}`: the vault's coins at a block this phone verified, two free slots, the
/// payment epoch and the fees. `owner` is the vault's address.
pub fn chain(args:&Value)->Result<Value>{
    let s=crate::balance::snapshot(args,true)?;
    let directory=Path::new(args["data_dir"].as_str().context("Missing device node directory")?);
    // A vault's address changes with every call; don't leave one saved file behind for each.
    for name in ["wallet","peer-wallet"] {let _=std::fs::remove_file(directory.join(format!("{name}-{}.json",s.owner.to_bech32())));}
    let taken=args["mempool"]["outputs"].as_array().into_iter().flatten().filter_map(Value::as_u64).collect::<std::collections::BTreeSet<_>>();
    let coins=s.slots.iter().filter(|(_,v)|**v!=SlotValue::EMPTY && crate::balance::owner_of(**v)==s.owner && noid_tx::native_assets::native_sequence(v.creation_id()).is_err())
        .map(|(i,v)|json!({"slot":i,"amount":v.amount().to_string(),"creation_id":v.creation_id().to_string()})).collect::<Vec<_>>();
    let free=s.slots.iter().filter(|(i,v)|**v==SlotValue::EMPTY && !taken.contains(&u64::from(**i))).map(|(i,_)|*i).take(2).collect::<Vec<_>>();
    ensure!(free.len()==2,"Refresh State to obtain available output slots");
    let floor=args["mempool"]["floor"].as_u64().unwrap_or(0);
    // Twice the minimum, so a fee that rises while the call waits doesn't strand it.
    let fee=|outputs|noid_chain::consensus::fees::fee_breakdown(1,outputs,s.header.active_slot_count,s.header.log_slots).required_total.max(floor).saturating_mul(2);
    Ok(json!({"tip":s.header.height,"proof_height":s.proof_height,"epoch_anchor":hex::encode(noid_chain::block_header::block_id(&s.anchor)),"time":s.header.timestamp,
        "coins":coins,"free_slots":free,"fee_pay":fee(2).to_string(),"fee_close":fee(1).to_string()}))
}

/// The page that spent one coin, from a block. The caller proves it belongs to the vault by following it, and that it
/// happened by finding the next coin with a proof, so nothing here has to be trusted.
fn spent_in(raw:&str,slot:Option<u32>,creation:Option<u64>,amount:Option<u64>)->Result<Option<(u64,String,String)>>{
    ensure!(raw.len()<=8*1024*1024,"Block exceeds the size limit");
    let payload=noid_chain::block::payload::BlockBodyPayload::decode(&hex::decode(raw)?).map_err(|e|anyhow::anyhow!("Block payload rejected: {e}"))?;
    let block=payload.block();
    for page in &block.transactions {
        if page.body.validity_bitmap & noid_tx::PAGED_SPEND_CONTRACT_BIT==0 || page.body.is_coinbase {continue;}
        if page.body.live_inputs().any(|(_,i)|slot.is_none_or(|s|i.slot_index==s) && creation.is_none_or(|c|i.creation_id==c) && amount.is_none_or(|a|i.amount==a)) {
            // A block holds plain transactions; the vault rules read contract pages, which have their own encoding.
            let bytes=noid_tx::TxPage::new(page.body.clone()).and_then(|p|p.to_bytes()).map_err(|e|anyhow::anyhow!("Vault call could not be read: {e}"))?;
            return Ok(Some((block.header.height,hex::encode(bytes),hex::encode(noid_chain::block_header::block_id(&block.header)))));
        }
    }
    Ok(None)
}
/// `{op:"guardian_find", slot, creation_id, txids:[…], heights:[from,to]}`: looks at the named transactions first, then
/// walks at most 400 blocks.
pub fn find(args:&Value)->Result<Value>{
    // Without a slot (a vault added from an old card) only the named transactions are looked at.
    let slot=args["slot"].as_u64().map(u32::try_from).transpose()?;
    // A coin made and spent between two checks has no number this phone saw; its exact amount stands in for it.
    let number=|k:&str|args[k].as_str().filter(|s|!s.is_empty()).map(str::parse::<u64>).transpose();
    let (creation,amount)=(number("creation_id")?,number("amount")?);
    ensure!(creation.is_some() || amount.is_some(),"Missing coin");
    let mut last=None;
    for endpoint in crate::balance::endpoints() {
        let attempt=(||->Result<Option<Value>>{
            let mut rpc=paramo1d::rpc::Rpc::new(&endpoint)?;
            let mut heights=Vec::new();
            for id in args["txids"].as_array().into_iter().flatten().take(12).filter_map(Value::as_str) {
                paramo1d_courier::decode_array::<32>(id)?;
                if let Some(h)=rpc.call("getTx",json!([id]))?["height"].as_u64() {heights.push(h);}
            }
            let (from,to)=(args["heights"][0].as_u64().unwrap_or(1),args["heights"][1].as_u64().unwrap_or(0));
            if slot.is_some() && from<=to {heights.extend((from..=to).take(400));}
            for h in heights {
                let raw=rpc.call("getBlock",json!([h]))?;
                let Some(raw)=raw.as_str() else {continue};
                if let Some((height,page,block))=spent_in(raw,slot,creation,amount)? {ensure!(height==h,"Block height mismatch");return Ok(Some(json!({"found":true,"height":height,"page":page,"block_hash":block})));}
            }
            Ok(None)
        })();
        match attempt {Ok(Some(v))=>return Ok(v),Ok(None)=>last=None,Err(e)=>last=Some(e)}
    }
    match last {Some(e)=>Err(e),None=>Ok(json!({"found":false}))}
}

/// What a signed vault call is, checked again right before it leaves the phone.
fn inspect(encoded:&str,txid:&str,height:u64)->Result<Vec<u8>>{
    ensure!(encoded.len()<=2*noid_tx::experimental_object::MAX_INTENT_BYTES,"Vault call exceeds the wire limit");
    let bytes=hex::decode(encoded)?;
    let call=ObjectIntent::from_bytes(&bytes).map_err(|e|anyhow::anyhow!("Invalid vault call: {e}"))?;
    ensure!(hex::encode(call.spend.logical_txid().0)==txid,"Vault call differs from the approved one");
    let auth=noid_gkr::WalletAuthorizationBundle::from_bytes(&call.spend.authorization_bytes).map_err(|e|anyhow::anyhow!("Invalid authorization: {e}"))?;
    noid_gkr::wallet_authorization::verify_experimental_object_authorization_for_version(&call.spend.pages[0],&call.opening,height,&auth,noid_chain::consensus::params::owner_authorization_version(height))
        .map_err(|e|anyhow::anyhow!("The network would refuse this vault call: {e}"))?;
    Ok(bytes)
}
/// `{op:"guardian_send", intent_hex, txid, height}`: the same signed bytes to each node, then straight to peers.
pub fn send(args:&Value)->Result<Value>{
    let (txid,encoded)=(hex32(args,"txid")?,args["intent_hex"].as_str().context("Missing vault call")?);
    let bytes=inspect(encoded,&txid,args["height"].as_u64().context("Missing height")?)?;
    let mut last=None;
    if args["paranoid_mode"].as_bool()!=Some(true) {
        for endpoint in crate::balance::endpoints() {
            match paramo1d::rpc::Rpc::new(&endpoint).and_then(|mut rpc|rpc.call("submitTxIntent",json!([encoded]))) {
                Ok(v) if v.as_str()==Some(txid.as_str())=>return Ok(json!({"submitted":true,"txid":txid,"via":endpoint})),
                Ok(_)=>last=Some(anyhow::anyhow!("The node returned a different transaction")),
                // Sent before and still waiting: that is success, not a failure.
                Err(e) if e.to_string().contains("AlreadyAdmitted")||e.to_string().to_lowercase().contains("already admitted")=>return Ok(json!({"submitted":true,"txid":txid,"already":true})),
                Err(e)=>last=Some(e),
            }
        }
    }
    let path=args["artifacts"].as_str().context("Missing verification parameters")?;
    match paramo1d::peer_broadcast(Path::new(path),bytes,&txid) {Ok(p)=>Ok(json!({"submitted":true,"txid":txid,"via":"peers","p2p":p})),Err(e)=>Err(last.unwrap_or(e))}
}

#[cfg(test)] mod tests {
    use super::*;
    use noid_poseidon2b::primitives::{derive_address,SpendSecret};
    use noid_tx::{experimental_object::applications,PagedSpendIntent,TxInput};
    /// Only the exact approved call, with a valid signature for that height, leaves the phone.
    #[test] fn a_vault_call_is_checked_again_before_sending(){
        let key=||SpendSecret::from_bytes([5;32]);let h=450_001;
        let o=applications::refundable_payment(derive_address(&SpendSecret::from_bytes([6;32])),derive_address(&key()),h+10,100_000);
        let page=o.build_call(TxInput{slot_index:1,amount:1_000_000,creation_id:3},2,20_000,[3;32],h,true).unwrap();
        let auth=noid_gkr::wallet_authorization::prove_experimental_object_authorization(&page,&o,h,noid_gkr::wallet_authorization::OwnerAuthWitness::new(key())).unwrap();
        let call=ObjectIntent{opening:o,spend:PagedSpendIntent::new(vec![page],auth.to_bytes().unwrap()).unwrap()};
        let id=hex::encode(call.spend.logical_txid().0);let text=hex::encode(call.to_bytes().unwrap());
        assert!(inspect(&text,&id,h).is_ok());assert!(inspect(&text,&"0".repeat(64),h).is_err());assert!(inspect(&text,&id,h+10).is_err(),"past the deadline another key is needed");
        let mut bad=text.clone().into_bytes();let n=bad.len()-40;bad[n]=if bad[n]==b'a'{b'b'}else{b'a'};assert!(inspect(std::str::from_utf8(&bad).unwrap(),&id,h).is_err());
        assert!(inspect("00",&id,h).is_err());
    }
    /// A real vault call from mainnet block 446,260: found by its coin, and not by a neighbouring one.
    #[test] fn reads_a_real_vault_call_from_a_mainnet_block(){
        let raw=include_str!("guardian_block_446260.hex").trim();
        let (height,page,_)=spent_in(raw,None,None,Some(5_000_000)).unwrap().unwrap();
        let p=noid_tx::TxPage::from_bytes(&hex::decode(&page).unwrap()).unwrap();let coin=p.body.inputs[0];
        assert_eq!((height,coin.slot_index),(446_260,624_281));assert_eq!((p.body.outputs[0].amount,p.body.outputs[1].amount),(4_533_702,446_298));
        assert!(spent_in(raw,Some(coin.slot_index),Some(coin.creation_id),None).unwrap().is_some());
        assert!(spent_in(raw,Some(coin.slot_index),Some(coin.creation_id+1),None).unwrap().is_none());
        assert!(spent_in(raw,None,None,Some(4_999_999)).unwrap().is_none());
    }
}
