//! Build 148 (owner 25 Dec: profile display changes are free after one approval). A "wallet proof" shows the names
//! service that this wallet approves one device key, without sending anything: it is an authorized one-page payment
//! of 1 micro-NOID from the wallet to itself whose epoch anchor is a hash of the approval message. That anchor is
//! never a block's, and the coin it names is made up, so the payment can't be mined. This module signs nothing else:
//! the message is built here from the wallet's own address and the device key, never taken from the caller.
//! Build 169 (website kit 0149): the same free proof for the payment details of an @name. That message is built here too,
//! from the name, this wallet's address, the service's request number and the hash the app worked out.
use serde_json::{json,Value};
use sha2::{Digest,Sha256};
use noid_tx::{PagedSpendIntent,TxBody,TxInput,TxOutput,TxPage};
use noid_poseidon2b::primitives::{Address,derive_address};
use zeroize::Zeroizing;

const DOMAIN:&str="parano1d-world:wallet-proof:v1\n";
/// The only message this module will prove: approving a device key for the names service.
pub fn message(address:&str,device_key_hex:&str)->Result<String,String>{
    if device_key_hex.len()!=64 || !device_key_hex.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b)) {return Err("Invalid device key".into());}
    Ok(format!("parano1d-world:inbox-key:{address}:{device_key_hex}"))
}
/// The one other message: this wallet sets the payment details of `name` to the document with this hash.
pub fn details_message(address:&str,name:&str,request:&str,hash:&str)->Result<String,String>{
    let plain=|s:&str,min:usize,max:usize,more:&[u8]|(min..=max).contains(&s.len())&&s.bytes().all(|b|b.is_ascii_digit()||b.is_ascii_lowercase()||more.contains(&b));
    if !plain(name,3,20,b"_") {return Err("Invalid name".into());}
    if !plain(request,12,12,b"") {return Err("Invalid request".into());}
    if hash.len()!=64||!hash.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b)) {return Err("Invalid hash".into());}
    Ok(format!("parano1d-world:name-payment-details:v1\nName: @{name}\nWallet: {address}\nRequest: {request}\nDetails: {hash}"))
}
/// `{op:"wallet_proof_check", address, name, request, hash, intent_hex}`: is this the holder's own signature over exactly
/// these details? Needs no secret.
pub fn verify(request:&Value)->Result<Value,String>{
    let s=|k:&str|request[k].as_str().ok_or_else(||format!("Missing {k}"));
    let address=s("address")?;
    let message=details_message(address,s("name")?,s("request")?,s("hash")?)?;
    let hex_=s("intent_hex")?;if hex_.len()>2_000_000 {return Err("Proof is too long".into());}
    check(&hex::decode(hex_).map_err(|_|"Invalid proof".to_string())?,address,&anchor(&message))?;
    Ok(json!({"valid":true,"message":message}))
}
pub fn anchor(message:&str)->[u8;32]{
    let mut h=Sha256::new();h.update(DOMAIN.as_bytes());h.update(message.as_bytes());h.finalize().into()
}
/// The one page: a made-up coin (slot 1, creation 1, 1 micro-NOID) of `owner` paid back to `owner` at slot 2, no fee.
pub fn page(owner:Address,anchor:[u8;32])->Result<TxPage,String>{
    let mut body=TxBody{epoch_anchor:anchor,fee:0,input_owner:owner,inputs:[TxInput::dummy();8],outputs:[TxOutput::dummy();2],
        validity_bitmap:1|noid_tx::output_bitmap_bit(0)|noid_tx::PAGED_SPEND_START_BIT|noid_tx::PAGED_SPEND_END_BIT,is_coinbase:false};
    body.inputs[0]=TxInput{slot_index:1,amount:1,creation_id:1};
    body.outputs[0]=TxOutput{slot_index:2,amount:1,owner};
    TxPage::new(body).map_err(|e|e.to_string())
}
/// `{op:"wallet_proof", device_key, account_index}` + the wallet secret → `{address, message, anchor_hex, pages_hex,
/// intent_hex, txid}`. Verified here before it is returned.
pub fn run(request:&Value,secret:Option<&[u8]>)->Result<Value,String>{
    let seed=Zeroizing::new(<[u8;32]>::try_from(secret.ok_or("Missing secret")?).map_err(|_|"Invalid secret length")?);
    let index=request["account_index"].as_u64().filter(|n|*n<=100000).ok_or("Invalid account index")? as u32;
    let key=crate::derive_secret(&seed,index);
    let owner=derive_address(&key);
    let address=owner.to_bech32();
    if let Some(expected)=request["expected_address"].as_str() { if expected!=address {return Err("Wrong wallet account".into());} } else {return Err("Missing expected address".into());}
    let message=match request.get("details") {
        Some(d)=>{
            if request.get("device_key").is_some() {return Err("One message at a time".into());}
            let s=|k:&str|d[k].as_str().ok_or_else(||format!("Missing {k}"));
            details_message(&address,s("name")?,s("request")?,s("hash")?)?
        }
        None=>message(&address,request["device_key"].as_str().ok_or("Missing device key")?)?,
    };
    let anchor=anchor(&message);
    let page=page(owner,anchor)?;
    let pages_hex=hex::encode(page.to_bytes().map_err(|e|e.to_string())?);
    let mut intent=PagedSpendIntent::new(vec![page],vec![]).map_err(|e|e.to_string())?;
    use noid_gkr::wallet_authorization::{prove_paged_spend_authorization,verify_paged_spend_authorization,OwnerAuthWitness};
    let auth=prove_paged_spend_authorization(&intent.pages,OwnerAuthWitness::new(key)).map_err(|e|e.to_string())?;
    verify_paged_spend_authorization(&intent.pages,&auth).map_err(|e|e.to_string())?;
    intent.authorization_bytes=auth.to_bytes().map_err(|e|e.to_string())?;
    let txid=hex::encode(intent.logical_txid().0);
    let bytes=intent.to_bytes().map_err(|e|e.to_string())?;
    check(&bytes,&address,&anchor)?;
    Ok(json!({"address":address,"message":message,"anchor_hex":hex::encode(anchor),"pages_hex":pages_hex,"intent_hex":hex::encode(bytes),"txid":txid}))
}
/// What the names service checks: one page, this anchor, no fee, one input, one output of 1 micro-NOID to the signer,
/// and a valid owner authorization.
pub fn check(intent_bytes:&[u8],address:&str,anchor:&[u8;32])->Result<(),String>{
    use noid_gkr::wallet_authorization::{WalletAuthorizationBundle,verify_paged_spend_authorization};
    let intent=PagedSpendIntent::from_bytes(intent_bytes).map_err(|e|e.to_string())?;
    if intent.pages.len()!=1 {return Err("Wallet proof must be one page".into());}
    let body=&intent.pages[0].body;
    let outputs:Vec<_>=body.live_outputs().collect();
    if body.epoch_anchor!=*anchor || body.fee!=0 || body.input_owner.to_bech32()!=address || body.live_input_count()!=1
        || outputs.len()!=1 || outputs[0].1.amount!=1 || outputs[0].1.owner.to_bech32()!=address {return Err("Wallet proof has the wrong shape".into());}
    let authorization=WalletAuthorizationBundle::from_bytes(&intent.authorization_bytes).map_err(|e|e.to_string())?;
    verify_paged_spend_authorization(&intent.pages,&authorization).map_err(|e|e.to_string())
}

#[cfg(test)] mod tests {
 use super::*;
 const ADDRESS:&str="o15crrzk2cwvmfsfngnnl9xc64jmnm9lxwa4en4653rj44w6xz76vshvt9ln";
 const DEVICE:&str="d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737";
 const ANCHOR:&str="3d5425b94e5851ff222dff1961683dcfe57b91e6f434488dd3b9cb0c95a5c3b0";
 const PAGES:&str="3d5425b94e5851ff222dff1961683dcfe57b91e6f434488dd3b9cb0c95a5c3b00000000000000000a60631595873369826689cfe53635596e7b2fcceed733aea911cab5768c2f69901000000010000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000020000000100000000000000a60631595873369826689cfe53635596e7b2fcceed733aea911cab5768c2f6990000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010d00";
 const TXID:&str="68b2cf60fa437d9397593ddc3338ae7a01e1eb3201bd4ec3297da579503dd0da";
 fn request()->Value{json!({"op":"wallet_proof","device_key":DEVICE,"account_index":0,"expected_address":ADDRESS})}
 /// Website vector A (names-device-approval-vectors.json, 25 Dec 2026): same address, message, anchor, page bytes and txid.
 #[test] fn matches_the_website_vector(){
    let out=run(&request(),Some(&[0x5a;32])).unwrap();
    assert_eq!(out["address"],ADDRESS);
    assert_eq!(out["message"],format!("parano1d-world:inbox-key:{ADDRESS}:{DEVICE}"));
    assert_eq!(out["anchor_hex"],ANCHOR);
    assert_eq!(out["pages_hex"],PAGES);
    assert_eq!(out["txid"],TXID);
    let bytes=hex::decode(out["intent_hex"].as_str().unwrap()).unwrap();
    check(&bytes,ADDRESS,&<[u8;32]>::try_from(hex::decode(ANCHOR).unwrap()).unwrap()).unwrap();
    assert!(crate::payment::inspect_signed(out["intent_hex"].as_str().unwrap()).unwrap()["epoch_anchor"]==ANCHOR);
 }
 /// The website's own signed intent for the same inputs (throwaway key 0x5a..; never fund its address).
 #[test] fn the_websites_own_intent_passes_the_same_check(){
    let vector=include_str!("testdata/wallet-proof-intent-1225.hex");
    check(&hex::decode(vector.trim()).unwrap(),ADDRESS,&<[u8;32]>::try_from(hex::decode(ANCHOR).unwrap()).unwrap()).unwrap();
 }
 #[test] fn signs_and_checks_a_names_payment_details(){
    let hash="ab".repeat(32);
    let ask=json!({"op":"wallet_proof","details":{"name":"grant_1","request":"abcdefghij12","hash":hash},"account_index":0,"expected_address":ADDRESS});
    let out=run(&ask,Some(&[0x5a;32])).unwrap();
    assert_eq!(out["message"],format!("parano1d-world:name-payment-details:v1\nName: @grant_1\nWallet: {ADDRESS}\nRequest: abcdefghij12\nDetails: {hash}"));
    let good=json!({"address":ADDRESS,"name":"grant_1","request":"abcdefghij12","hash":hash,"intent_hex":out["intent_hex"]});
    assert_eq!(verify(&good).unwrap()["valid"],true);
    for (k,v) in [("name","grant_2"),("request","abcdefghij13"),("hash",&"cd".repeat(32)[..]),("address","o1other"),("intent_hex","00")] {let mut bad=good.clone();bad[k]=json!(v);assert!(verify(&bad).is_err(),"{k}");}
    // a proof made for a device key is never a proof of payment details
    let mut other=good.clone();other["intent_hex"]=run(&request(),Some(&[0x5a;32])).unwrap()["intent_hex"].clone();assert!(verify(&other).is_err());
    for (k,v) in [("name","Gr"),("name","a\nWallet: x"),("request",""),("request","a b"),("request","a\nb"),("hash","AB")] {let mut bad=ask.clone();bad["details"][k]=json!(v);assert!(run(&bad,Some(&[0x5a;32])).is_err(),"{k} {v}");}
    let mut two=ask.clone();two["device_key"]=json!(DEVICE);assert!(run(&two,Some(&[0x5a;32])).is_err());
 }
 #[test] fn refuses_anything_but_a_device_approval(){
    let mut wrong=request();wrong["expected_address"]=json!("o1other");assert!(run(&wrong,Some(&[0x5a;32])).unwrap_err().contains("Wrong wallet"));
    let mut none=request();none.as_object_mut().unwrap().remove("expected_address");assert!(run(&none,Some(&[0x5a;32])).is_err());
    for bad in ["","D04AB232742BB4AB3A1368BD4615E4E6D0224AB71A016BAF8520A332C9778737","d04a","zz4ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737"] {
        let mut r=request();r["device_key"]=json!(bad);assert!(run(&r,Some(&[0x5a;32])).is_err(),"{bad}");
    }
    assert!(run(&request(),None).is_err());
    let out=run(&request(),Some(&[0x5a;32])).unwrap();
    let bytes=hex::decode(out["intent_hex"].as_str().unwrap()).unwrap();
    assert!(check(&bytes,ADDRESS,&[7;32]).is_err());assert!(check(&bytes,"o1other",&<[u8;32]>::try_from(hex::decode(ANCHOR).unwrap()).unwrap()).is_err());
 }
}
