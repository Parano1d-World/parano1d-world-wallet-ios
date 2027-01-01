// SPDX-License-Identifier: Apache-2.0
//! Vaults that pay people: allowance, salary, family trust and time capsule.
//!
//! Every key here is an ordinary wallet account, because no key can choose where
//! the money goes: each vault can pay one receiver, on its schedule, and return
//! the rest to one fixed address. The network enforces all of it.
//!
//! * allowance: the receiver takes one payment when due; a late one moves the next. From the end the funder gets the rest.
//! * salary: the same, but missed payments stay owed until the end.
//! * trust: until the date the funder can send everything to the safe, and nobody can do anything else. From the date
//!   the receiver takes one payment per period, and the last piece closes it.
//! * capsule: nobody can touch it until the date. Then the receiver opens it.

use super::sdk::{address, Chain, Res};
use noid_core::Block128;
use noid_gkr::wallet_authorization::{prove_experimental_object_authorization as prove, verify_experimental_object_authorization as verify, OwnerAuthWitness};
use noid_poseidon2b::primitives::{derive_address, Address, SpendSecret};
use noid_tx::{canonical_paged_spend_auth, experimental_object::{
    integer_program::{pack_state, unpack_state, Instruction, Opcode, Operand, Predicate, PredicateSource, Register},
    policy::{CLAIM_CLOSE, CLAIM_CONTINUE, RECOVERY_CLOSE, RECOVERY_CONTINUE}, ObjectIntent, ObjectOpening, ObjectRules, PROGRAM_STEPS},
    PagedSpendIntent, TxInput, TxOutput, TxPage};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind { Allowance, Salary, Trust, Capsule }
const KINDS: [Kind; 4] = [Kind::Allowance, Kind::Salary, Kind::Trust, Kind::Capsule];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Terms {
    pub kind: Kind,
    pub funder: Address,
    /// Where the money returns. For a trust this is the owner's safe.
    pub back: Address,
    pub receiver: Address,
    pub payment: u64,
    pub period: u64,
    /// The first payment. A trust starts on its date, a capsule has no payments.
    pub first_due: u64,
    /// Allowance and salary: the end. Trust: the date it starts to pay. Capsule: the date it opens.
    pub date: u64,
    pub max_fee: u64,
}

impl Terms {
    fn check(&self, now: u64) -> Res<()> {
        let bad = |t: &str| Err(t.to_owned());
        if [self.funder, self.back, self.receiver].iter().any(|a| a.0 == [0; 32]) { return bad("That is not a NOID address."); }
        if self.receiver == self.funder || self.receiver == self.back { return bad("Choose someone else's address."); }
        if self.max_fee == 0 { return bad("The network fee limit can't be zero."); }
        if self.date <= now || self.date > 100_000_000 { return bad("Choose a later date."); }
        if self.kind == Kind::Capsule { return if self.payment == 0 && self.period == 0 { Ok(()) } else { bad("A time capsule has no payments.") }; }
        if self.payment <= self.max_fee || self.payment > i64::MAX as u64 { return bad("The payment is too small."); }
        if self.period == 0 || self.period > 10_000_000 { return bad("Choose how often they are paid."); }
        if self.kind != Kind::Trust && self.first_due >= self.date { return bad("The end must be after the first payment."); }
        Ok(())
    }
    fn open(&self) -> ObjectOpening {
        use {Opcode::*, Operand as O, Register as R};
        let i = Instruction::new;
        let before = Predicate::BEFORE_DEADLINE;
        let on = |source| Predicate { source, inverted: false };
        let (s0, s1) = (on(PredicateSource::Scratch0), on(PredicateSource::Scratch1));
        let steps: Vec<Instruction> = match self.kind {
            Kind::Allowance => vec![
                i(AssertLessOrEqual, R::State0, O::State1, O::Height, 0).when(before),
                i(AssertEqual, R::State0, O::Payout, O::Immediate, self.payment).when(before),
                i(Add, R::State0, O::State0, O::One, 0).when(before),
                i(Add, R::State1, O::Height, O::Immediate, self.period).when(before)],
            Kind::Salary => vec![
                i(AssertLessOrEqual, R::State0, O::State1, O::Height, 0).when(before),
                i(AssertEqual, R::State0, O::Payout, O::Immediate, self.payment).when(before),
                i(Add, R::State0, O::State0, O::One, 0).when(before),
                i(Add, R::State1, O::State1, O::Immediate, self.period).when(before)],
            Kind::Trust => vec![
                // From the date: nothing before it is due, whether paying or closing.
                i(AssertLessOrEqual, R::State0, O::State1, O::Height, 0).when(before.not()),
                // Closing is only for the last piece; before the date it is the owner's way out.
                i(Move, R::Scratch0, O::AfterDeadline, O::Zero, 0).when(on(PredicateSource::Terminal)),
                i(AssertLessOrEqual, R::State0, O::InputAmount, O::Immediate, self.last_piece()).when(s0),
                i(Move, R::Scratch1, O::AfterDeadline, O::Zero, 0).when(on(PredicateSource::Terminal).not()),
                i(AssertEqual, R::State0, O::Payout, O::Immediate, self.payment).when(s1),
                i(Add, R::State0, O::State0, O::One, 0).when(s1),
                i(Add, R::State1, O::State1, O::Immediate, self.period).when(s1)],
            Kind::Capsule => vec![],
        };
        let mut program = [[Block128(0); 2]; PROGRAM_STEPS];
        for (to, step) in program.iter_mut().zip(steps) { *to = step.to_fields(); }
        let (claim, claim_to, recovery, recovery_to, modes) = match self.kind {
            Kind::Allowance | Kind::Salary => (self.receiver, self.receiver, self.funder, self.back, CLAIM_CONTINUE | RECOVERY_CLOSE),
            Kind::Trust => (self.funder, self.back, self.receiver, self.receiver, CLAIM_CLOSE | RECOVERY_CONTINUE | RECOVERY_CLOSE),
            Kind::Capsule => (self.receiver, self.receiver, self.receiver, self.receiver, RECOVERY_CLOSE),
        };
        ObjectOpening {
            program, state: pack_state([0, match self.kind { Kind::Trust => self.date, Kind::Capsule => 0, _ => self.first_due }]),
            claim_authority: claim, recovery_authority: recovery, deadline: self.date, claim_recipient: claim_to, recovery_recipient: recovery_to,
            rules: ObjectRules { max_fee: self.max_fee, min_retained: if self.kind == Kind::Capsule { 0 } else { self.max_fee }, max_payout: self.payment, modes },
        }
    }
    /// A trust holding no more than this can be closed by the receiver: one payment plus both fee reserves.
    fn last_piece(&self) -> u64 { self.payment.saturating_add(self.max_fee).saturating_add(self.max_fee) }
    /// What must go in so that every payment and its fee fit, and the closing fee is still there.
    pub fn lock(&self, payments: u64) -> Option<u64> { payments.checked_mul(self.payment.checked_add(self.max_fee)?)?.checked_add(self.max_fee).filter(|v| *v <= i64::MAX as u64) }
}

/// Reads the terms back and rebuilds the whole record from them. Anything that is not exactly one of the four is refused.
pub fn terms(o: &ObjectOpening) -> Res<Terms> {
    let imm = |n: usize| Instruction::from_fields(o.program[n]).map(|x| x.immediate).unwrap_or(0);
    for kind in KINDS {
        let (funder, back, receiver) = match kind {
            Kind::Trust => (o.claim_authority, o.claim_recipient, o.recovery_authority),
            _ => (o.recovery_authority, o.recovery_recipient, o.claim_authority),
        };
        let t = Terms { kind, funder, back, receiver, payment: o.rules.max_payout, period: match kind { Kind::Trust => imm(6), Kind::Capsule => 0, _ => imm(3) },
            first_due: unpack_state(o.state)[1], date: o.deadline, max_fee: o.rules.max_fee };
        let mut same = t.open(); same.state = o.state;
        if same == *o { return Ok(t); }
    }
    Err("This is not a payment vault.".into())
}
pub fn opening(t: &str) -> Res<ObjectOpening> {
    let o = ObjectOpening::from_bytes(&hex::decode(t).map_err(|_| "The vault record is damaged.")?).map_err(|_| "The vault record is damaged.")?;
    terms(&o)?; Ok(o)
}
fn text(o: &ObjectOpening) -> Res<String> { o.to_bytes().map(hex::encode).map_err(|e| e.to_string()) }
fn page(t: &str) -> Res<TxPage> { TxPage::from_bytes(&hex::decode(t).map_err(|_| "That transaction is damaged.")?).map_err(|_| "That transaction is damaged.".into()) }
fn txid(p: &TxPage) -> Res<String> { Ok(hex::encode(canonical_paged_spend_auth(std::slice::from_ref(p)).map_err(|e| e.to_string())?.logical_txid.0)) }

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Create { kind: Kind, funder: String, back: String, receiver: String, payment: String, period: u64, first_due: u64, date: u64, max_fee: String, payments: u64, now: u64 }
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Plan { opening: String, page: String, height: u64 }

fn create(c: Create) -> Res<Value> {
    let n = |s: &str| s.parse::<u64>().map_err(|_| "not a whole number".to_owned());
    let t = Terms { kind: c.kind, funder: address(&c.funder)?, back: address(&c.back)?, receiver: address(&c.receiver)?, payment: n(&c.payment)?, period: c.period,
        first_due: c.first_due, date: c.date, max_fee: n(&c.max_fee)? };
    t.check(c.now)?;
    let lock = if c.kind == Kind::Capsule { 0 } else {
        if !(1..=1200).contains(&c.payments) { return Err("Choose between 1 and 1200 payments.".into()); }
        // Every payment must come due before the funder can take the rest back.
        if c.kind != Kind::Trust && c.first_due.saturating_add(c.period.saturating_mul(c.payments - 1)) >= c.date { return Err("The end must be after the last payment.".into()); }
        t.lock(c.payments).ok_or("That is more than a vault can hold.")?
    };
    let o = t.open(); let hex = text(&o)?; let back = terms(&o)?;
    // A capsule holds only its person: nothing can go back to the funder, so the record doesn't name one.
    if opening(&hex)? != o || back.kind != t.kind || back.receiver != t.receiver || (t.kind != Kind::Capsule && (back.funder != t.funder || back.back != t.back)) { return Err("These settings can't be used.".into()); }
    Ok(json!({"opening": hex, "vault": o.root().to_bech32(), "lock": lock.to_string()}))
}
fn inspect(hex: &str, tip: u64) -> Res<Value> {
    let o = opening(hex)?; let t = terms(&o)?; let [paid, due] = unpack_state(o.state); let h = tip + 1; let open = h >= t.date;
    let may = match t.kind {
        Kind::Allowance | Kind::Salary => if open { "close" } else if h >= due { "collect" } else { "wait" },
        Kind::Trust => if !open { "close" } else if h >= due { "collect" } else { "wait" },
        Kind::Capsule => if open { "close" } else { "wait" },
    };
    Ok(json!({"kind": t.kind, "vault": o.root().to_bech32(), "funder": t.funder.to_bech32(), "back": t.back.to_bech32(), "receiver": t.receiver.to_bech32(), "payment": t.payment.to_string(),
        "period": t.period, "date": t.date, "max_fee": t.max_fee.to_string(), "paid": paid, "due": due, "may": may, "who": o.authority_at(h).to_bech32(), "last_piece": t.last_piece().to_string()}))
}
fn plan(hex: &str, chain: &Chain, close: bool) -> Res<Value> {
    let o = opening(hex)?; let t = terms(&o)?; let h = chain.tip + 1; let due = unpack_state(o.state)[1]; let open = h >= t.date;
    let anchor: [u8; 32] = hex::decode(&chain.epoch_anchor).ok().and_then(|b| b.try_into().ok()).ok_or("The network data is damaged.")?;
    if chain.fee > t.max_fee { return Err("The network fee is above this vault's limit right now. Try again later.".into()); }
    let pays = match t.kind { Kind::Trust => open, Kind::Capsule => false, _ => !open };
    if !close && !pays { return Err(match t.kind { Kind::Trust | Kind::Capsule => "This vault hasn't reached its date yet.", _ => "This vault has ended. What is left goes back." }.into()); }
    if pays && h < due { return Err("The next payment isn't due yet.".into()); }
    if close && matches!(t.kind, Kind::Allowance | Kind::Salary | Kind::Capsule) && !open { return Err("This vault hasn't reached its date yet.".into()); }
    if close && t.kind == Kind::Trust && open && chain.amount > t.last_piece() { return Err("Only the last piece can close this vault.".into()); }
    let input = TxInput { slot_index: chain.slot, amount: chain.amount, creation_id: chain.creation_id };
    let p = if close { o.build_call(input, chain.free_slots[0], chain.fee, anchor, h, true) } else {
        if chain.amount < t.payment.saturating_add(chain.fee).saturating_add(t.max_fee) { return Err("There isn't enough left in this vault for a whole payment.".into()); }
        o.build_payment(input, chain.free_slots[0], chain.fee, anchor, h, TxOutput { slot_index: chain.free_slots[1], amount: t.payment, owner: t.receiver }) }
        .map_err(|e| format!("The vault rules refused this ({e})."))?;
    let c = o.check_call(&p, h).map_err(|e| format!("The vault rules refused this ({e})."))?;
    let next = if c.terminal { None } else { Some(text(&o.successor(c.next))?) };
    let out = if c.terminal { p.body.outputs[0] } else { p.body.outputs[1] };
    Ok(json!({"plan": Plan { opening: hex.to_owned(), page: hex::encode(p.to_bytes().map_err(|e| e.to_string())?), height: h },
        "review": {"action": if c.terminal { "close" } else { "collect" }, "to": out.owner.to_bech32(), "amount": out.amount.to_string(), "fee": chain.fee.to_string(), "signer": c.authority.to_bech32(),
            "txid": txid(&p)?, "left": if c.terminal { "0".into() } else { p.body.outputs[0].amount.to_string() }, "next_opening": next}}))
}
fn sign(p: &Plan, approved: Option<&str>, secret: SpendSecret) -> Res<Value> {
    let (o, pg) = (opening(&p.opening)?, page(&p.page)?); let id = txid(&pg)?;
    if approved != Some(id.as_str()) { return Err("Approval does not match this vault call".into()); }
    let need = o.check_call(&pg, p.height).map_err(|e| format!("The vault rules refused this ({e})."))?.authority;
    if derive_address(&secret) != need { return Err("This device doesn't hold the key this vault needs.".into()); }
    let auth = prove(&pg, &o, p.height, OwnerAuthWitness::new(secret)).map_err(|e| e.to_string())?;
    verify(&pg, &o, p.height, &auth).map_err(|e| e.to_string())?;
    let bytes = ObjectIntent { opening: o, spend: PagedSpendIntent::new(vec![pg], auth.to_bytes().map_err(|e| e.to_string())?).map_err(|e| e.to_string())? }.to_bytes().map_err(|e| e.to_string())?;
    Ok(json!({"intent_hex": hex::encode(bytes), "txid": id}))
}
/// What a call found on the chain did, and the vault's next record.
fn follow(hex: &str, pg: &str, height: u64) -> Res<Value> {
    let (o, p) = (opening(hex)?, page(pg)?);
    let c = o.check_call(&p, height).map_err(|_| "That transaction doesn't belong to this vault.")?;
    let out = if c.terminal { p.body.outputs[0] } else { p.body.outputs[1] };
    Ok(json!({"opening": if c.terminal { None } else { Some(text(&o.successor(c.next))?) }, "call": {"action": if c.terminal { "close" } else { "collect" }, "to": out.owner.to_bech32(), "amount": out.amount.to_string(),
        "fee": p.body.fee.to_string(), "spent_slot": p.body.inputs[0].slot_index, "spent_amount": p.body.inputs[0].amount.to_string(), "next_slot": p.body.outputs[0].slot_index,
        "left": if c.terminal { "0".into() } else { p.body.outputs[0].amount.to_string() }, "txid": txid(&p)?}}))
}
/// `{op:"guardian_pay_*"}`. Only "sign" sees a key: an ordinary account of this wallet.
pub fn run(v: &Value, master: Option<&[u8]>) -> Res<Value> {
    let s = |k: &str| v[k].as_str().ok_or(format!("Missing {k}"));
    let n = |k: &str| v[k].as_u64().ok_or(format!("Missing {k}"));
    fn part<T: for<'a> Deserialize<'a>>(v: &Value, k: &str) -> Res<T> { serde_json::from_value(v[k].clone()).map_err(|e| format!("{k}: {e}")) }
    match v["op"].as_str().unwrap_or("") {
        "guardian_pay_create" => create(part(v, "terms")?),
        "guardian_pay_inspect" => inspect(s("opening")?, n("tip")?),
        "guardian_pay_plan" => plan(s("opening")?, &part(v, "chain")?, v["close"].as_bool() == Some(true)),
        "guardian_pay_follow" => follow(s("opening")?, s("page")?, n("height")?),
        "guardian_pay_sign" => {
            let m = zeroize::Zeroizing::new(<[u8; 32]>::try_from(master.ok_or("Missing key")?).map_err(|_| "Key length")?);
            let index = n("account_index")?; if index > 100_000 { return Err("Invalid account index".into()); }
            sign(&part(v, "plan")?, v["approved_txid"].as_str(), crate::derive_secret(&m, index as u32))
        }
        _ => Err("Unsupported vault operation".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const NOID: u64 = 1_000_000; const NOW: u64 = 450_000; const MONTH: u64 = 86_400; const FEE: u64 = 200_000;
    fn ask(v: Value, m: u8) -> Res<Value> { run(&v, Some(&[m; 32])) }
    fn own(m: u8) -> String { derive_address(&crate::derive_secret(&[m; 32], 0)).to_bech32() }
    // 7 funds, 8 is the safe, 9 receives, 6 is a stranger.
    fn make(kind: &str, pay: u64, count: u64, first: u64, date: u64) -> Res<(String, u64)> {
        let cap = kind == "capsule";
        let r = ask(json!({"op":"guardian_pay_create","terms":{"kind":kind,"funder":own(7),"back":own(if kind == "trust" {8} else {7}),"receiver":own(9),"payment":if cap {"0".into()} else {(pay*NOID).to_string()},
            "period":if cap {0} else {MONTH},"first_due":first,"date":date,"max_fee":FEE.to_string(),"payments":count,"now":NOW}}), 1)?;
        Ok((r["opening"].as_str().unwrap().into(), r["lock"].as_str().unwrap().parse().unwrap()))
    }
    fn chain(tip: u64, amount: u64, fee: u64) -> Value { json!({"tip":tip,"epoch_anchor":"03".repeat(32),"slot":5,"amount":amount.to_string(),"creation_id":"9","free_slots":[6,7],"fee":fee.to_string()}) }
    fn go(o: &str, height: u64, amount: u64, close: bool) -> Res<(Option<String>, u64, Value)> {
        let r = ask(json!({"op":"guardian_pay_plan","opening":o,"chain":chain(height - 1, amount, FEE),"close":close}), 1)?;
        let f = ask(json!({"op":"guardian_pay_follow","opening":o,"page":r["plan"]["page"],"height":height}), 1).unwrap();
        assert_eq!(f["opening"], r["review"]["next_opening"]); assert_eq!(f["call"]["amount"], r["review"]["amount"]);
        Ok((r["review"]["next_opening"].as_str().map(str::to_owned), r["review"]["left"].as_str().unwrap().parse().unwrap(), r))
    }
    fn amount(r: &Value) -> u64 { r["review"]["amount"].as_str().unwrap().parse().unwrap() }

    #[test] fn salary_pays_every_month_and_missed_pay_stays_owed() {
        let end = NOW + 13 * MONTH; let (o, lock) = make("salary", 30, 12, NOW + MONTH, end).unwrap(); assert_eq!(lock, 12 * (30 * NOID + FEE) + FEE);
        assert!(go(&o, NOW + MONTH - 1, lock, false).is_err(), "before payday"); assert!(go(&o, NOW + MONTH, lock, true).is_err(), "the employer can't take it back early");
        let (mut o, mut left, r) = go(&o, NOW + MONTH, lock, false).map(|(n, l, r)| (n.unwrap(), l, r)).unwrap(); assert_eq!(r["review"]["to"], own(9)); assert_eq!(r["review"]["signer"], own(9)); assert_eq!(amount(&r), 30 * NOID);
        assert!(go(&o, NOW + MONTH + 1, left, false).is_err(), "twice in one month");
        // Three months missed: three payments in a row, the fourth is refused.
        for _ in 0..3 { let (n, l, _) = go(&o, NOW + 4 * MONTH, left, false).unwrap(); o = n.unwrap(); left = l; } assert!(go(&o, NOW + 4 * MONTH + 2, left, false).is_err());
        for _ in 0..8 { let (n, l, _) = go(&o, NOW + 12 * MONTH, left, false).unwrap(); o = n.unwrap(); left = l; } assert_eq!(left, FEE, "all twelve fit, with every fee at its limit");
        assert!(go(&o, end, left + NOID, false).is_err(), "nothing is paid after the end");
        let (none, _, r) = go(&o, end, left + NOID, true).unwrap(); assert!(none.is_none()); assert_eq!(r["review"]["to"], own(7)); assert_eq!(r["review"]["signer"], own(7));
    }
    #[test] fn allowance_never_pays_a_missed_week_twice() {
        let (o, lock) = make("allowance", 5, 4, NOW + 10, NOW + 6 * MONTH).unwrap();
        let (n, left, _) = go(&o, NOW + 3 * MONTH, lock, false).unwrap(); let n = n.unwrap(); assert!(go(&n, NOW + 3 * MONTH + 1, left, false).is_err()); assert!(go(&n, NOW + 4 * MONTH - 1, left, false).is_err()); go(&n, NOW + 4 * MONTH, left, false).unwrap();
        assert_eq!(ask(json!({"op":"guardian_pay_inspect","opening":n,"tip":NOW+4*MONTH}), 1).unwrap()["may"], "collect");
    }
    #[test] fn a_trust_is_the_owners_until_its_date_then_pays_by_the_month() {
        let date = NOW + 10 * MONTH; let (o, lock) = make("trust", 30, 6, 0, date).unwrap();
        assert!(go(&o, date - 1, lock, false).is_err()); let (_, _, r) = go(&o, NOW + 5, lock, true).unwrap(); assert_eq!(r["review"]["to"], own(8), "only to the safe"); assert_eq!(r["review"]["signer"], own(7));
        assert!(go(&o, date, lock, true).is_err(), "the whole of it can't be taken at once");
        let (mut o, mut left) = (o, lock);
        for m in 0..6 { assert!(m == 0 || go(&o, date + m * MONTH - 1, left, false).is_err()); let (n, l, r) = go(&o, date + m * MONTH, left, false).unwrap(); assert_eq!(r["review"]["to"], own(9)); o = n.unwrap(); left = l; }
        assert_eq!(left, FEE); assert!(go(&o, date + 6 * MONTH, left, false).is_err());
        // A cheaper network leaves more behind: the last piece closes to the receiver, once it is due.
        assert!(go(&o, date + 6 * MONTH - 1, 2 * NOID, true).is_err()); let (none, _, r) = go(&o, date + 6 * MONTH, 2 * NOID, true).unwrap(); assert!(none.is_none()); assert_eq!(r["review"]["to"], own(9)); assert_eq!(amount(&r), 2 * NOID - FEE);
        // Whatever is left, one of the two always works: nothing can be stranded.
        for left in [FEE + 1, 2 * FEE, 30 * NOID, 30 * NOID + 2 * FEE - 1, 30 * NOID + 2 * FEE, 30 * NOID + 2 * FEE + 1, 31 * NOID] { assert!(go(&o, date + 6 * MONTH, left, true).is_ok() || go(&o, date + 6 * MONTH, left, false).is_ok(), "{left}"); }
    }
    #[test] fn a_capsule_opens_only_on_its_date_and_only_for_its_person() {
        let (o, _) = make("capsule", 0, 0, 0, NOW + 20 * MONTH).unwrap();
        for h in [NOW + 1, NOW + 20 * MONTH - 1] { assert!(go(&o, h, 100 * NOID, true).is_err()); assert!(go(&o, h, 100 * NOID, false).is_err()); }
        let (_, _, r) = go(&o, NOW + 20 * MONTH, 100 * NOID, true).unwrap(); assert_eq!(r["review"]["to"], own(9)); assert_eq!(r["review"]["signer"], own(9));
    }
    #[test] fn only_the_right_wallet_signs_and_only_what_was_reviewed() {
        let (o, lock) = make("salary", 30, 2, NOW + 1, NOW + 4 * MONTH).unwrap(); let (_, _, r) = go(&o, NOW + 5, lock, false).unwrap();
        let sign = |m: u8, id: &str| ask(json!({"op":"guardian_pay_sign","plan":r["plan"],"approved_txid":id,"account_index":0}), m); let id = r["review"]["txid"].as_str().unwrap();
        for wrong in [6, 7, 8] { assert!(sign(wrong, id).is_err()); } assert!(sign(9, "00").is_err());
        let s = sign(9, id).unwrap(); let i = ObjectIntent::from_bytes(&hex::decode(s["intent_hex"].as_str().unwrap()).unwrap()).unwrap(); assert_eq!(i.opening, opening(&o).unwrap());
    }
    #[test] fn bad_terms_and_foreign_records_are_refused() {
        assert!(make("salary", 30, 12, NOW + MONTH, NOW + 12 * MONTH).is_err(), "the last payday must come before the end"); assert!(make("salary", 30, 0, NOW + 1, NOW + MONTH).is_err()); assert!(make("capsule", 0, 0, 0, NOW).is_err()); assert!(make("salary", 0, 1, NOW + 1, NOW + MONTH).is_err());
        let (o, _) = make("trust", 30, 6, 0, NOW + MONTH).unwrap(); let good = opening(&o).unwrap();
        let mut any = good.clone(); any.rules.modes |= 16; assert!(terms(&any).is_err()); let mut out = good.clone(); out.recovery_recipient = address(&own(6)).unwrap(); assert!(terms(&out).is_err()); let mut p = good.clone(); p.program[2][0] = Block128(0); p.program[2][1] = Block128(0); assert!(terms(&p).is_err());
        assert!(super::super::sdk::opening(&o).is_err(), "a payment vault is never taken for a Guardian vault");
        let bytes = hex::decode(&o).unwrap(); let mut taken = 0; for at in 0..bytes.len() { let mut b = bytes.clone(); b[at] ^= 1; if let Ok(x) = opening(&hex::encode(b)) { taken += 1; assert_ne!(x.root(), good.root()); } } println!("{taken} of {} single changes read as other terms, each with another address", bytes.len());
    }
    /// A thief with every key tries every moment and every edit. Money only ever reaches the receiver or the way back.
    #[test] fn no_call_ever_pays_a_stranger() {
        let mut seed = 0xD1CE_5EED_1234_5678u64; let mut r = move |n: u64| { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; seed % n }; let (mut tries, mut passed) = (0u64, 0u64);
        for (kind, first) in [("allowance", NOW + 10), ("salary", NOW + 10), ("trust", 0), ("capsule", 0)] {
            let date = NOW + 7 * MONTH; let (text, lock) = make(kind, 30, 6, first, date).unwrap(); let o = opening(&text).unwrap(); let bal = lock.max(100 * NOID); let home = [address(&own(9)).unwrap(), if kind == "trust" { address(&own(8)).unwrap() } else { address(&own(7)).unwrap() }]; let thief = address(&own(6)).unwrap();
            for _ in 0..5_000 {
                tries += 1; let h = NOW + [1, 10, MONTH, 7 * MONTH - 1, 7 * MONTH, 9 * MONTH, r(20 * MONTH)][r(7) as usize]; let fee = [1, 20_000, FEE][r(3) as usize]; let close = r(2) == 0; let input = TxInput { slot_index: 5, amount: bal, creation_id: 9 };
                let pay = [30 * NOID, 30 * NOID - 1, 30 * NOID + 1, 1, r(bal) + 1][r(5) as usize]; let to = [thief, home[0], home[1]][r(3) as usize];
                let Ok(mut p) = (if close { o.build_call(input, 6, fee, [3; 32], h, true) } else { o.build_payment(input, 6, fee, [3; 32], h, TxOutput { slot_index: 7, amount: pay, owner: to }) }) else { continue };
                if r(3) == 0 { let k = usize::from(!close); p.body.outputs[k].owner = thief; }
                if let Ok(c) = o.check_call(&p, h) { passed += 1; let out = if c.terminal { p.body.outputs[0] } else { assert_eq!(p.body.outputs[1].amount, 30 * NOID); p.body.outputs[1] }; assert!(home.contains(&out.owner), "{kind}"); }
            }
        }
        println!("{tries} attacks on payment vaults, {passed} calls allowed, none to a stranger"); assert!(passed > 300);
    }
}
