// SPDX-License-Identifier: Apache-2.0
//! The JSON layer every app uses. It plans, explains and signs vault calls.
//! It opens no connection and keeps nothing: the caller supplies chain facts it
//! has verified and stores the returned opening.
//!
//! Amounts are decimal strings in micro-NOID. Addresses are o1… text.

use super::{first_word, status, Status, Terms, DEFAULT_SLACK};
use noid_gkr::wallet_authorization::{
    prove_experimental_object_authorization as prove, verify_experimental_object_authorization as verify,
    OwnerAuthWitness,
};
use noid_poseidon2b::primitives::{derive_address, Address, SpendSecret};
use noid_tx::{
    canonical_paged_spend_auth,
    experimental_object::{ObjectIntent, ObjectOpening},
    PagedSpendIntent, TxInput, TxOutput, TxPage,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub type Res<T> = Result<T, String>;

mod text {
    use serde::{Deserialize, Deserializer, Serializer};
    pub fn serialize<S: Serializer>(v: &u64, s: S) -> Result<S::Ok, S::Error> { s.serialize_str(&v.to_string()) }
    pub fn deserialize<'d, D: Deserializer<'d>>(d: D) -> Result<u64, D::Error> {
        let t = String::deserialize(d)?;
        if t.is_empty() || t.len() > 20 || !t.bytes().all(|b| b.is_ascii_digit()) || (t.len() > 1 && t.starts_with('0')) { return Err(serde::de::Error::custom("not a whole number")); }
        t.parse().map_err(serde::de::Error::custom)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Create {
    pub vault_key: String,
    pub safe: String,
    #[serde(default)]
    pub approved: Option<String>,
    #[serde(default)]
    pub heir: Option<String>,
    pub now: u64,
    pub deadline: u64,
    pub delay_blocks: u64,
    #[serde(with = "text")]
    pub pocket: u64,
    #[serde(with = "text")]
    pub max_payout: u64,
    #[serde(with = "text")]
    pub max_fee: u64,
}

/// The vault's coin and what the network looked like when it was read.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Chain {
    pub tip: u64,
    pub epoch_anchor: String,
    pub slot: u32,
    #[serde(with = "text")]
    pub amount: u64,
    #[serde(with = "text")]
    pub creation_id: u64,
    /// Two free slots.
    pub free_slots: [u32; 2],
    #[serde(with = "text")]
    pub fee: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    /// Starts the countdown. `to` is fixed from then on.
    Announce { to: String },
    Withdraw { to: String, #[serde(with = "text")] amount: u64 },
    Instant { #[serde(with = "text")] amount: u64 },
    ClawBack {},
    /// Heir, or the owner's safe when there is no heir, from the deadline.
    Recover {},
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub opening: String,
    pub page: String,
    pub height: u64,
    pub action: Action,
}

pub fn address(t: &str) -> Res<Address> {
    let a = Address::parse(t).map_err(|_| "That is not a NOID address.".to_owned())?;
    if a.to_bech32() != t { return Err("That is not a NOID address.".into()); }
    Ok(a)
}
pub fn opening(t: &str) -> Res<ObjectOpening> {
    let o = ObjectOpening::from_bytes(&hex::decode(t).map_err(|_| "The vault record is damaged.")?).map_err(|_| "The vault record is damaged.")?;
    terms(&o)?;
    Ok(o)
}
/// Reads the terms back and rebuilds the program from them, so a record with any
/// other program, recipient rule or mode is refused, whoever supplied it.
pub fn terms(o: &ObjectOpening) -> Res<Terms> {
    use noid_tx::experimental_object::integer_program::Instruction;
    let bad = || "This is not a Guardian vault.".to_owned();
    let imm = |i: usize| Instruction::from_fields(o.program[i]).map(|x| x.immediate).ok_or_else(bad);
    let (delay, pocket) = (imm(8)?, imm(14)?);
    let words = [imm(0)?, imm(1)?];
    let matches = |a: &Address| (0..2).all(|i| u64::from_le_bytes(a.0[i * 8..i * 8 + 8].try_into().unwrap()) == words[i]);
    let approved = if matches(&o.claim_recipient) { None } else {
        // Only 128 bits are in the program; the full address is kept by the app.
        let mut a = [0u8; 32]; a[..8].copy_from_slice(&words[0].to_le_bytes()); a[8..16].copy_from_slice(&words[1].to_le_bytes()); Some(Address(a))
    };
    let t = Terms {
        vault_key: o.claim_authority, safe: o.claim_recipient, approved,
        heir: (o.recovery_authority != o.claim_recipient).then_some(o.recovery_authority),
        deadline: o.deadline, delay_blocks: delay, pocket, max_payout: o.rules.max_payout, max_fee: o.rules.max_fee,
    };
    let mut same = t.open(0).map_err(|_| bad())?;
    same.state = o.state;
    if same != *o { return Err(bad()); }
    Ok(t)
}

pub fn create(c: &Create) -> Res<Value> {
    let some = |v: &Option<String>| v.as_deref().map(address).transpose();
    let t = Terms { vault_key: address(&c.vault_key)?, safe: address(&c.safe)?, approved: some(&c.approved)?, heir: some(&c.heir)?,
        deadline: c.deadline, delay_blocks: c.delay_blocks, pocket: c.pocket, max_payout: c.max_payout, max_fee: c.max_fee };
    let o = t.open(c.now).map_err(|e| format!("These settings can't be used ({e:?})."))?;
    let text = hex::encode(o.to_bytes().map_err(|e| e.to_string())?);
    opening(&text)?;
    Ok(json!({"opening": text, "vault": o.root().to_bech32(), "smallest_withdrawal": t.smallest_withdrawal().to_string()}))
}

pub fn inspect(opening_hex: &str, tip: u64) -> Res<Value> {
    let o = opening(opening_hex)?; let t = terms(&o)?;
    let state = match status(&o) {
        Status::Idle { pocket_left } => json!({"state": "idle", "pocket_left": pocket_left.to_string()}),
        Status::Announced { unlock, .. } => json!({"state": if tip + 1 >= unlock { "ready" } else { "countdown" }, "unlock": unlock, "blocks_left": unlock.saturating_sub(tip + 1)}),
    };
    Ok(json!({"vault": o.root().to_bech32(), "safe": t.safe.to_bech32(), "heir": t.heir.map(|a| a.to_bech32()), "vault_key": t.vault_key.to_bech32(),
        "deadline": t.deadline, "past_deadline": tip + 1 >= t.deadline, "delay_blocks": t.delay_blocks, "pocket": t.pocket.to_string(),
        "max_payout": t.max_payout.to_string(), "max_fee": t.max_fee.to_string(), "smallest_withdrawal": t.smallest_withdrawal().to_string(), "status": state}))
}

fn micro(v: u64) -> String { format!("{}.{:06}", v / 1_000_000, v % 1_000_000) }

/// `approved` is the full approved address, kept by the app at setup.
pub fn plan(opening_hex: &str, approved: Option<&str>, chain: &Chain, action: Action) -> Res<(Plan, Value)> {
    let o = opening(opening_hex)?; let t = terms(&o)?; let h = chain.tip + 1;
    let anchor: [u8; 32] = hex::decode(&chain.epoch_anchor).ok().and_then(|b| b.try_into().ok()).ok_or("The network data is damaged.")?;
    let input = TxInput { slot_index: chain.slot, amount: chain.amount, creation_id: chain.creation_id };
    if chain.fee > t.max_fee { return Err(format!("The network fee is above this vault's limit of {} NOID.", micro(t.max_fee))); }
    if matches!(action, Action::Recover {}) != (h >= t.deadline) {
        return Err(if h >= t.deadline { "The check-in date has passed. Only the heir can open this vault now." } else { "This vault can't be opened by the heir yet." }.into());
    }
    if t.sealed() && !matches!(action, Action::ClawBack {} | Action::Recover {}) { return Err("This vault is locked. The only way out is a claw back to your safe.".into()); }
    let room = chain.amount.saturating_sub(chain.fee).saturating_sub(t.max_fee);
    let pay = |to: Address, amount: u64| -> Res<TxPage> {
        if amount > t.max_payout { return Err(format!("This vault sends at most {} NOID at a time.", micro(t.max_payout))); }
        if amount > room { return Err(format!("{} NOID must stay in the vault so you can always claw back. The most you can send now is {} NOID.", micro(t.max_fee), micro(room))); }
        o.build_payment(input, chain.free_slots[0], chain.fee, anchor, h, TxOutput { slot_index: chain.free_slots[1], amount, owner: to }).map_err(|e| format!("The vault rules refused this ({e})."))
    };
    let small = |amount: u64| if amount < t.smallest_withdrawal() { Err(format!("The smallest amount is {} NOID.", micro(t.smallest_withdrawal()))) } else { Ok(()) };
    let approved = match approved { Some(a) => { let a = address(a)?; if Some(a.0[..16].to_vec()) != t.approved.map(|x| x.0[..16].to_vec()) { return Err("That is not this vault's approved address.".into()); } a } None => t.safe };
    let other = |to: &str| -> Res<Address> {
        let a = address(to)?;
        if a.0[..16] == approved.0[..16] { return Err("That address is paid at once. Use an instant payment.".into()); }
        if a == o.root() || a == t.vault_key { return Err("Choose an address that isn't this vault or its own key.".into()); }
        Ok(a)
    };
    let page = match &action {
        Action::Announce { to } => {
            let to = other(to)?;
            if !matches!(status(&o), Status::Idle { .. }) { return Err("A withdrawal is already counting down.".into()); }
            pay(to, t.announcement(chain.tip, DEFAULT_SLACK))?
        }
        Action::Withdraw { to, amount } => {
            let to = other(to)?; small(*amount)?;
            match status(&o) {
                Status::Idle { .. } => return Err("Start the countdown first.".into()),
                Status::Announced { unlock, .. } if h < unlock => return Err(format!("The countdown ends at block {unlock}.")),
                Status::Announced { destination_word, .. } if destination_word != first_word(&to) => return Err("This countdown was started for another address.".into()),
                _ => pay(to, *amount)?,
            }
        }
        Action::Instant { amount } => {
            small(*amount)?;
            match status(&o) {
                Status::Announced { .. } => return Err("Instant payments pause while a withdrawal is counting down.".into()),
                Status::Idle { pocket_left } if *amount > pocket_left => return Err(format!("{} NOID is left for instant payments. It refills after a full countdown withdrawal.", micro(pocket_left))),
                _ => pay(approved, *amount)?,
            }
        }
        Action::ClawBack {} | Action::Recover {} => o.build_call(input, chain.free_slots[0], chain.fee, anchor, h, true).map_err(|e| format!("The vault rules refused this ({e})."))?,
    };
    let checked = o.check_call(&page, h).map_err(|e| e.to_string())?;
    let next = (!checked.terminal).then(|| o.successor(checked.next));
    let out = if checked.terminal { page.body.outputs[0] } else { page.body.outputs[1] };
    let review = json!({
        "action": action, "to": out.owner.to_bech32(), "amount": out.amount.to_string(), "fee": chain.fee.to_string(), "signer": checked.authority.to_bech32(),
        "txid": hex::encode(canonical_paged_spend_auth(std::slice::from_ref(&page)).map_err(|e| e.to_string())?.logical_txid.0),
        "left_in_vault": if checked.terminal { "0".into() } else { page.body.outputs[0].amount.to_string() },
        "next_opening": next.as_ref().map(|n| n.to_bytes().map(hex::encode)).transpose().map_err(|e| e.to_string())?,
        "next_vault": next.as_ref().map(|n| n.root().to_bech32()),
        "unlock": next.as_ref().and_then(|n| match status(n) { Status::Announced { unlock, .. } => Some(unlock), _ => None }),
    });
    Ok((Plan { opening: opening_hex.to_owned(), page: hex::encode(page.to_bytes().map_err(|e| e.to_string())?), height: h, action }, review))
}

/// Signs exactly the reviewed plan. Refuses a key that isn't the one the vault asks for.
pub fn sign(plan: &Plan, secret: SpendSecret) -> Res<String> {
    let o = opening(&plan.opening)?;
    let page = TxPage::from_bytes(&hex::decode(&plan.page).map_err(|_| "The plan is damaged.")?).map_err(|_| "The plan is damaged.")?;
    let need = o.check_call(&page, plan.height).map_err(|e| format!("The vault rules refused this ({e})."))?.authority;
    if derive_address(&secret) != need { return Err("This device doesn't hold the key this vault needs.".into()); }
    let auth = prove(&page, &o, plan.height, OwnerAuthWitness::new(secret)).map_err(|e| e.to_string())?;
    verify(&page, &o, plan.height, &auth).map_err(|e| e.to_string())?;
    let bytes = ObjectIntent { opening: o, spend: PagedSpendIntent::new(vec![page], auth.to_bytes().map_err(|e| e.to_string())?).map_err(|e| e.to_string())? }.to_bytes().map_err(|e| e.to_string())?;
    Ok(hex::encode(bytes))
}

/// Follows one call found on the chain. Gives the vault's next record, or `None`
/// when it was closed. This rebuilds a vault from its first record and history.
pub fn follow(opening_hex: &str, page_hex: &str, height: u64) -> Res<Option<String>> {
    let o = opening(opening_hex)?;
    let page = TxPage::from_bytes(&hex::decode(page_hex).map_err(|_| "That transaction is damaged.")?).map_err(|_| "That transaction is damaged.")?;
    let c = o.check_call(&page, height).map_err(|_| "That transaction doesn't belong to this vault.")?;
    if c.terminal { return Ok(None); }
    o.successor(c.next).to_bytes().map(|b| Some(hex::encode(b))).map_err(|e| e.to_string())
}

/// "Play the thief": builds what someone holding the vault's key could try and asks the vault's own rules, the same
/// `check_call` the network runs. It skips the app's friendlier checks on purpose. Nothing is signed and no
/// transaction is given back, so this can't move anything.
pub fn attempt(opening_hex: &str, chain: &Chain, kind: &str, to: &str, amount: u64) -> Res<Value> {
    let o = opening(opening_hex)?; let (to, h) = (address(to)?, chain.tip + 1);
    let input = TxInput { slot_index: chain.slot, amount: chain.amount, creation_id: chain.creation_id }; let anchor = [3u8; 32];
    let tried = match kind {
        // A payment out of the vault, exactly as large as the thief likes.
        "pay" => o.build_payment(input, chain.free_slots[0], chain.fee, anchor, h, TxOutput { slot_index: chain.free_slots[1], amount, owner: to }),
        // A real claw back with the destination swapped for the thief's.
        "redirect" => { let mut page = o.build_call(input, chain.free_slots[0], chain.fee, anchor, h, true).map_err(|e| e.to_string())?; page.body.outputs[0].owner = to; TxPage::new(page.body).map_err(|e| e.to_string()).map(Ok)? }
        _ => return Err("Unsupported vault operation".into()),
    };
    Ok(match tried.and_then(|page| o.check_call(&page, h)) { Ok(_) => json!({"allowed": true}), Err(e) => json!({"allowed": false, "rule": e.to_string()}) })
}

/// Vault keys live far above every ordinary account number, so one can never be an everyday address.
pub const KEY_BASE: u32 = 0x4700_0000;
pub const KEYS: u64 = 1000;

/// `{op:"guardian_*"}` + the wallet's master key for "key" and "sign" only.
/// A vault's key comes from the wallet's own recovery key, so restoring the wallet restores it.
pub fn run(v: &Value, master: Option<&[u8]>) -> Res<Value> {
    let s = |k: &str| v[k].as_str().map(str::to_owned).ok_or(format!("Missing {k}"));
    let n = |k: &str| v[k].as_u64().ok_or(format!("Missing {k}"));
    fn part<T: for<'a> Deserialize<'a>>(v: &Value, k: &str) -> Res<T> { serde_json::from_value(v[k].clone()).map_err(|e| format!("{k}: {e}")) }
    let key = || -> Res<SpendSecret> {
        let index = n("vault_index")?; if index >= KEYS { return Err("Invalid vault number".into()); }
        let mut m = zeroize::Zeroizing::new(<[u8; 32]>::try_from(master.ok_or("Missing key")?).map_err(|_| "Key length")?);
        // A vault code mixes in a second secret: neither the wallet key nor the code can open the vault alone.
        if let Some(code) = v["vault_code"].as_str() {
            let code = zeroize::Zeroizing::new(hex::decode(code).map_err(|_| "Invalid vault code")?);
            if code.len() != 16 { return Err("Invalid vault code".into()); }
            let mut h = sha3::Sha3_256::default();
            use sha3::Digest;
            h.update(b"p1w-guardian-code:1"); h.update(&m[..]); h.update(&code[..]); h.update(index.to_le_bytes());
            m.copy_from_slice(&h.finalize());
        }
        Ok(crate::derive_secret(&m, KEY_BASE + index as u32))
    };
    if v["op"].as_str().is_some_and(|op| op.starts_with("guardian_pay_")) { return super::pay::run(v, master); }
    match v["op"].as_str().unwrap_or("") {
        "guardian_key" => Ok(json!({"address": derive_address(&key()?).to_bech32()})),
        "guardian_create" => create(&part(v, "terms")?),
        "guardian_inspect" => inspect(&s("opening")?, n("tip")?),
        "guardian_plan" => { let (p, r) = plan(&s("opening")?, v["approved"].as_str(), &part(v, "chain")?, part(v, "do")?)?; Ok(json!({"plan": p, "review": r})) }
        "guardian_sign" => { let p: Plan = part(v, "plan")?; if v["approved_txid"].as_str() != Some(txid(&p)?.as_str()) { return Err("Approval does not match this vault call".into()); }
            Ok(json!({"intent_hex": sign(&p, key()?)?, "txid": txid(&p)?})) }
        // The heir, or the owner's safe: an ordinary wallet account opens the vault after the deadline.
        "guardian_recover_sign" => { let p: Plan = part(v, "plan")?; if p.action != (Action::Recover {}) { return Err("Only a recovery can be signed this way".into()); }
            if v["approved_txid"].as_str() != Some(txid(&p)?.as_str()) { return Err("Approval does not match this vault call".into()); }
            let m = zeroize::Zeroizing::new(<[u8; 32]>::try_from(master.ok_or("Missing key")?).map_err(|_| "Key length")?);
            let index = n("account_index")?; if index > 100_000 { return Err("Invalid account index".into()); }
            Ok(json!({"intent_hex": sign(&p, crate::derive_secret(&m, index as u32))?, "txid": txid(&p)?})) }
        "guardian_try" => attempt(&s("opening")?, &part(v, "chain")?, &s("kind")?, &s("to")?, s("amount")?.parse().map_err(|_| "Invalid amount")?),
        "guardian_follow" => { let next = follow(&s("opening")?, &s("page")?, n("height")?)?; let p = seen(&s("opening")?, &s("page")?, n("height")?)?; Ok(json!({"opening": next, "call": p})) }
        _ => Err("Unsupported vault operation".into()),
    }
}
fn txid(p: &Plan) -> Res<String> {
    let page = TxPage::from_bytes(&hex::decode(&p.page).map_err(|_| "The plan is damaged.")?).map_err(|_| "The plan is damaged.")?;
    Ok(hex::encode(canonical_paged_spend_auth(std::slice::from_ref(&page)).map_err(|e| e.to_string())?.logical_txid.0))
}
/// What a call found on the chain did, in words the app can show.
fn seen(opening_hex: &str, page_hex: &str, height: u64) -> Res<Value> {
    let o = opening(opening_hex)?; let t = terms(&o)?;
    let page = TxPage::from_bytes(&hex::decode(page_hex).map_err(|_| "That transaction is damaged.")?).map_err(|_| "That transaction is damaged.")?;
    let c = o.check_call(&page, height).map_err(|_| "That transaction doesn't belong to this vault.")?;
    let out = if c.terminal { page.body.outputs[0] } else { page.body.outputs[1] };
    let action = if c.terminal { if height < t.deadline { "claw_back" } else { "recover" } }
        else if matches!(status(&o.successor(c.next)), Status::Announced { .. }) { "announce" }
        else if matches!(status(&o), Status::Announced { .. }) { "withdraw" } else { "instant" };
    Ok(json!({"action": action, "to": out.owner.to_bech32(), "amount": out.amount.to_string(), "fee": page.body.fee.to_string(), "height": height,
        "spent_slot": page.body.inputs[0].slot_index, "spent_amount": page.body.inputs[0].amount.to_string(), "next_slot": page.body.outputs[0].slot_index,
        "left": if c.terminal { "0".into() } else { page.body.outputs[0].amount.to_string() },
        "txid": hex::encode(canonical_paged_spend_auth(std::slice::from_ref(&page)).map_err(|e| e.to_string())?.logical_txid.0)}))
}

#[cfg(test)]
mod tests {
    use super::*;
    const NOID: u64 = 1_000_000;
    fn ask(v: Value, m: u8) -> Res<Value> { run(&v, Some(&[m; 32])) }
    fn own(m: u8, i: u32) -> String { derive_address(&crate::derive_secret(&[m; 32], i)).to_bech32() }
    fn vault() -> (String, String) {
        let key = ask(json!({"op":"guardian_key","vault_index":0}), 7).unwrap()["address"].as_str().unwrap().to_owned();
        let c = ask(json!({"op":"guardian_create","terms":{"vault_key":key,"safe":own(8,0),"now":450_000,"deadline":700_000,"delay_blocks":2880,"pocket":(5*NOID).to_string(),"max_payout":(50*NOID).to_string(),"max_fee":NOID.to_string()}}), 7).unwrap();
        (c["opening"].as_str().unwrap().into(), key)
    }
    fn chain(tip: u64) -> Value { json!({"tip":tip,"epoch_anchor":"03".repeat(32),"slot":5,"amount":(100*NOID).to_string(),"creation_id":"9","free_slots":[6,7],"fee":"20000"}) }
    #[test] fn vault_key_is_never_an_account() {
        let (_, key) = vault(); assert!((0..50).all(|i| own(7, i) != key));
        assert!(ask(json!({"op":"guardian_key","vault_index":1000}), 7).is_err());
        assert!(crate::run(format!(r#"{{"op":"address","account_index":{KEY_BASE}}}"#).as_bytes(), Some(&[7; 32])).is_err());
    }
    #[test] fn a_vault_code_is_needed_together_with_the_wallet_key() {
        let key = |m: u8, code: Option<&str>| ask(match code { Some(c) => json!({"op":"guardian_key","vault_index":0,"vault_code":c}), None => json!({"op":"guardian_key","vault_index":0}) }, m);
        let (a, b) = ("11".repeat(16), "12".repeat(16));
        let with = key(7, Some(&a)).unwrap()["address"].as_str().unwrap().to_owned();
        assert_eq!(with, key(7, Some(&a)).unwrap()["address"]);
        assert!(with != key(7, None).unwrap()["address"] && with != key(7, Some(&b)).unwrap()["address"] && with != key(8, Some(&a)).unwrap()["address"]);
        assert!(key(7, Some("11")).is_err() && key(7, Some("zz")).is_err());
        let o = ask(json!({"op":"guardian_create","terms":{"vault_key":with,"safe":own(8,0),"now":450_000,"deadline":1_501_200,"delay_blocks":172_800,"pocket":"0","max_payout":"1674001","max_fee":NOID.to_string()}}), 7).unwrap()["opening"].as_str().unwrap().to_owned();
        let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":{"action":"announce","to":own(9,0)}}), 7).unwrap();
        let sign = |code: Option<&str>| { let mut r = json!({"op":"guardian_sign","plan":p["plan"],"vault_index":0,"approved_txid":p["review"]["txid"]}); if let Some(c) = code { r["vault_code"] = json!(c); } ask(r, 7) };
        assert!(sign(None).is_err(), "the wallet key alone"); assert!(sign(Some(&b)).is_err(), "a wrong code"); sign(Some(&a)).unwrap();
    }
    /// "Deep lock": 60 days, and only the smallest withdrawal. Everything can still be clawed back at once.
    #[test] fn a_deep_lock_lets_out_only_the_minimum_but_claws_back_at_once() {
        let key = ask(json!({"op":"guardian_key","vault_index":0}), 7).unwrap()["address"].as_str().unwrap().to_owned();
        let c = ask(json!({"op":"guardian_create","terms":{"vault_key":key,"safe":own(8,0),"now":450_000,"deadline":1_501_200,"delay_blocks":172_800,"pocket":"0","max_payout":"1674001","max_fee":NOID.to_string()}}), 7).unwrap();
        let o = c["opening"].as_str().unwrap();
        let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":{"action":"announce","to":own(9,0)}}), 7).unwrap();
        let started = p["review"]["next_opening"].as_str().unwrap(); let unlock = p["review"]["unlock"].as_u64().unwrap();
        assert!(p["review"]["amount"].as_str().unwrap().parse::<u64>().unwrap() < NOID);
        let take = |tip: u64, amount: &str| ask(json!({"op":"guardian_plan","opening":started,"chain":chain(tip),"do":{"action":"withdraw","to":own(9,0),"amount":amount}}), 7);
        assert!(take(unlock - 1000, "1674001").is_err(), "before the 60 days"); assert!(take(unlock, "1674002").is_err(), "one more than the minimum"); take(unlock, "1674001").unwrap();
        let back = ask(json!({"op":"guardian_plan","opening":started,"chain":chain(450_130),"do":{"action":"claw_back"}}), 7).unwrap(); assert_eq!(back["review"]["to"], own(8, 0)); assert_eq!(back["review"]["left_in_vault"], "0");
    }
    /// A sealed vault: the limit is 0, so the vault key can do nothing but send everything to the safe.
    #[test] fn a_sealed_vault_lets_out_nothing_and_claws_back_at_once() {
        let key = ask(json!({"op":"guardian_key","vault_index":0}), 7).unwrap()["address"].as_str().unwrap().to_owned();
        let terms = |pocket: &str| json!({"op":"guardian_create","terms":{"vault_key":key,"safe":own(8,0),"now":450_000,"deadline":1_501_200,"delay_blocks":2880,"pocket":pocket,"max_payout":"0","max_fee":NOID.to_string()}});
        assert!(ask(terms("5000000"), 7).is_err(), "no-wait payments and a sealed vault don't go together");
        let c = ask(terms("0"), 7).unwrap(); let o = c["opening"].as_str().unwrap(); assert_eq!(inspect(o, 450_100).unwrap()["max_payout"], "0");
        for go in [json!({"action":"announce","to":own(9,0)}), json!({"action":"withdraw","to":own(9,0),"amount":"1"}), json!({"action":"instant","amount":"1"})] { assert!(ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":go}), 7).unwrap_err().to_string().contains("locked")); }
        let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":{"action":"claw_back"}}), 7).unwrap(); assert_eq!(p["review"]["to"], own(8, 0)); assert_eq!(p["review"]["left_in_vault"], "0");
        ask(json!({"op":"guardian_sign","plan":p["plan"],"vault_index":0,"approved_txid":p["review"]["txid"]}), 7).unwrap();
        let f = ask(json!({"op":"guardian_follow","opening":o,"page":p["plan"]["page"],"height":450_101}), 7).unwrap(); assert_eq!(f["call"]["action"], "claw_back");
        let r = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(1_501_200),"do":{"action":"recover"}}), 8).unwrap(); assert_eq!(r["review"]["to"], own(8, 0));
    }
    /// Every button in "Play the thief", judged by the network's own rules.
    #[test] fn a_thief_with_the_key_is_refused_by_the_rules_themselves() {
        let (o, _) = vault(); let (thief, second) = (own(9, 0), own(9, 1));
        let go = |o: &str, tip: u64, kind: &str, to: &str, amount: u64| ask(json!({"op":"guardian_try","opening":o,"chain":chain(tip),"kind":kind,"to":to,"amount":amount.to_string()}), 7).unwrap();
        for amount in [98 * NOID, 50 * NOID, 10 * NOID] { let r = go(&o, 450_100, "pay", &thief, amount); assert_eq!(r["allowed"], false, "{amount}"); }
        assert_eq!(go(&o, 450_100, "redirect", &thief, 0)["allowed"], false); assert_eq!(go(&o, 450_100, "redirect", &own(8, 0), 0)["allowed"], true, "the safe itself");
        let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":{"action":"announce","to":thief}}), 7).unwrap();
        let (run, unlock) = (p["review"]["next_opening"].as_str().unwrap(), p["review"]["unlock"].as_u64().unwrap());
        assert_eq!(go(run, unlock - 2, "pay", &thief, 50 * NOID)["allowed"], false, "one block early"); assert_eq!(go(run, unlock - 1, "pay", &thief, 50 * NOID)["allowed"], true, "the countdown is over");
        assert_eq!(go(run, unlock - 1, "pay", &second, 50 * NOID)["allowed"], false, "another address"); assert_eq!(go(run, unlock - 1, "pay", &thief, 50 * NOID + 1)["allowed"], false, "above the limit");
        assert_eq!(go(run, 450_130, "redirect", &thief, 0)["allowed"], false);
        let r = go(&o, 450_100, "pay", &thief, 50 * NOID); assert_eq!(r.as_object().unwrap().len(), 2, "only the verdict comes back, never a transaction");
        assert!(ask(json!({"op":"guardian_try","opening":o,"chain":chain(1),"kind":"sign","to":thief,"amount":"1"}), 7).is_err());
    }
    #[test] fn a_claw_back_is_signed_only_as_reviewed_and_is_recognised_on_the_chain() {
        let (o, _) = vault(); let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":{"action":"claw_back"}}), 7).unwrap();
        assert_eq!(p["review"]["to"], own(8, 0));
        assert!(ask(json!({"op":"guardian_sign","plan":p["plan"],"vault_index":0,"approved_txid":"00"}), 7).is_err());
        assert!(ask(json!({"op":"guardian_sign","plan":p["plan"],"vault_index":1,"approved_txid":p["review"]["txid"]}), 7).is_err());
        assert!(ask(json!({"op":"guardian_recover_sign","plan":p["plan"],"account_index":0,"approved_txid":p["review"]["txid"]}), 8).is_err());
        let s = ask(json!({"op":"guardian_sign","plan":p["plan"],"vault_index":0,"approved_txid":p["review"]["txid"]}), 7).unwrap();
        let i = ObjectIntent::from_bytes(&hex::decode(s["intent_hex"].as_str().unwrap()).unwrap()).unwrap(); assert_eq!(i.opening.root().to_bech32(), inspect(&o, 1).unwrap()["vault"]);
        let f = ask(json!({"op":"guardian_follow","opening":o,"page":p["plan"]["page"],"height":450_101}), 7).unwrap(); assert!(f["opening"].is_null()); assert_eq!(f["call"]["action"], "claw_back");
    }
    #[test] fn with_no_heir_the_safe_opens_it_after_the_deadline() {
        let (o, _) = vault(); let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(700_000),"do":{"action":"recover"}}), 8).unwrap();
        assert!(ask(json!({"op":"guardian_recover_sign","plan":p["plan"],"account_index":0,"approved_txid":p["review"]["txid"]}), 9).is_err());
        ask(json!({"op":"guardian_recover_sign","plan":p["plan"],"account_index":0,"approved_txid":p["review"]["txid"]}), 8).unwrap();
    }
    #[test] fn an_announcement_is_seen_with_its_destination() {
        let (o, _) = vault(); let p = ask(json!({"op":"guardian_plan","opening":o,"chain":chain(450_100),"do":{"action":"announce","to":own(9,0)}}), 7).unwrap();
        let f = ask(json!({"op":"guardian_follow","opening":o,"page":p["plan"]["page"],"height":450_110}), 7).unwrap();
        assert_eq!((f["call"]["action"].as_str(), f["call"]["to"].as_str()), (Some("announce"), Some(own(9, 0).as_str()))); assert_eq!(f["opening"], p["review"]["next_opening"]);
        assert_eq!((f["call"]["spent_slot"].as_u64(), f["call"]["spent_amount"].as_str(), f["call"]["next_slot"].as_u64()), (Some(5), Some("100000000"), Some(6)));
    }
}
#[cfg(test)]
mod size {
    /// The vault card must fit one QR code (2,953 bytes at the lowest correction level).
    #[test] fn two_records_fit_one_code() {
        let a = |n: u8| noid_poseidon2b::primitives::derive_address(&crate::derive_secret(&[n; 32], 0)).to_bech32();
        let c = super::run(&serde_json::json!({"op":"guardian_create","terms":{"vault_key":a(1),"safe":a(2),"heir":a(3),"approved":a(4),"now":450_000,"deadline":5_700_000,"delay_blocks":86_400,"pocket":"50000000","max_payout":"5000000000000","max_fee":"1000000"}}), None).unwrap();
        let bytes = c["opening"].as_str().unwrap().len() / 2; println!("opening {bytes} bytes"); assert!((bytes * 2 + 400) * 4 / 3 < 2_900, "{bytes}");
    }
}
