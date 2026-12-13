//! Build 89/287 (ONE staking, owner 13 Dec: "no staking on phone it is only approvals"). A stake is an ordinary
//! `TransferToken` to the wallet's own address whose first native output carries an unlock block (website recipe,
//! 13 Dec). The phone's own planner builds it; before anything is signed this checks the intent is exactly the lock
//! the person approved: one locked balance of exactly this asset, units and block at their own address, every other
//! native output theirs and unlocked, and the operation a transfer of that same asset. Anything else is refused.
use noid_poseidon2b::primitives::Address;
use noid_tx::native_assets::{transition::NativeOperation, wire::NativeIntent, AssetId, NativeOpening};
use parano1d_authorization::native::{types::NativeClientIntentKind, NativeOperationPlan};
use serde_json::Value;

/// Blocks a day at 30 s a block, and the longest published lock (90 days) plus the website's margin.
pub const BLOCKS_PER_DAY: u64 = 2880;
pub const MAX_LOCK_BLOCKS: u64 = 90 * BLOCKS_PER_DAY + 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExpectedLock {
    pub asset: [u8; 32],
    pub units: u64,
    pub unlock_height: u64,
}

fn hex32(text: &str) -> Result<[u8; 32], String> {
    if text.len() != 64 || !text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
        return Err("Invalid asset id".into());
    }
    let bytes = hex::decode(text).map_err(|_| "Invalid asset id")?;
    bytes.try_into().map_err(|_| "Invalid asset id".into())
}

fn canonical(text: &str) -> Result<u64, String> {
    if text.is_empty() || text.len() > 20 || !text.bytes().all(|b| b.is_ascii_digit()) || (text.len() > 1 && text.starts_with('0')) {
        return Err("Invalid lock amount".into());
    }
    let n: u64 = text.parse().map_err(|_| "Invalid lock amount")?;
    if n == 0 { return Err("Invalid lock amount".into()); }
    Ok(n)
}

impl ExpectedLock {
    /// `{ "asset_id": 64 hex, "units": "decimal", "unlock_height": number }`, nothing else.
    pub fn parse(value: &Value) -> Result<Self, String> {
        let object = value.as_object().ok_or("Invalid lock terms")?;
        if object.len() != 3 || !object.keys().all(|k| ["asset_id", "units", "unlock_height"].contains(&k.as_str())) {
            return Err("Invalid lock terms".into());
        }
        let asset = hex32(value["asset_id"].as_str().ok_or("Invalid asset id")?)?;
        let units = canonical(value["units"].as_str().ok_or("Invalid lock amount")?)?;
        let unlock_height = value["unlock_height"].as_u64().filter(|h| *h > 0 && *h < (1 << 53)).ok_or("Invalid unlock block")?;
        Ok(Self { asset, units, unlock_height })
    }
}

/// The unlock block must be after the block this transaction goes into, and no further out than the longest lock.
pub fn height_in_range(candidate_height: u64, unlock_height: u64) -> bool {
    unlock_height > candidate_height && unlock_height <= candidate_height.saturating_add(MAX_LOCK_BLOCKS)
}

/// The parts of a plan a lock check reads (kept separate so tests can build real intents without a whole plan).
pub struct LockedPlan<'a> {
    pub owner: &'a str,
    pub candidate_height: u64,
    pub operation_kind: bool,
    pub intent_hex: &'a str,
    pub intent_id: &'a str,
}

impl<'a> LockedPlan<'a> {
    pub fn of(plan: &'a NativeOperationPlan) -> Self {
        let p = &plan.native_plan;
        Self {
            owner: &p.owner,
            candidate_height: p.candidate_height,
            operation_kind: matches!(p.intent_kind, NativeClientIntentKind::Operation),
            intent_hex: &p.unsigned_intent_hex,
            intent_id: &p.intent_id,
        }
    }
    /// Every native output of a token transfer, from the intent's own bytes.
    fn transfer_outputs(&self) -> Result<(AssetId, Vec<NativeOpening>), String> {
        if !self.operation_kind { return Err("Not a token transfer".into()); }
        let bytes = hex::decode(self.intent_hex).map_err(|_| "Invalid native intent")?;
        let intent = NativeIntent::from_bytes(&bytes).map_err(|e| e.to_string())?;
        let facts = intent.validate_structure().map_err(|e| e.to_string())?;
        let NativeOperation::TransferToken { asset } = facts.operation else { return Err("Not a token transfer".into()) };
        let owner = Address::parse(self.owner).map_err(|e| e.to_string())?;
        if facts.authority != owner { return Err("Not a transfer from this wallet".into()); }
        if hex::encode(facts.logical_txid.0) != self.intent_id { return Err("Transaction id does not match the plan".into()); }
        Ok((asset, intent.output_openings.iter().flatten().copied().collect()))
    }
    /// Exactly the approved lock, and nothing else locked or sent elsewhere.
    pub fn verify_lock(&self, lock: &ExpectedLock) -> Result<(), String> {
        let owner = Address::parse(self.owner).map_err(|e| e.to_string())?;
        if !height_in_range(self.candidate_height, lock.unlock_height) {
            return Err("The unlock block is outside the allowed range".into());
        }
        let (asset, outputs) = self.transfer_outputs()?;
        if asset.0 != lock.asset { return Err("The plan locks a different token".into()); }
        let mut locked = 0;
        for output in &outputs {
            let NativeOpening::TokenBalance(b) = output else { return Err("Unexpected native output in a stake".into()) };
            if b.owner != owner || b.asset != asset { return Err("A stake must stay at your own address".into()); }
            if b.unlock_height == 0 { continue; }
            if b.units != lock.units || b.unlock_height != lock.unlock_height { return Err("The locked amount or block differs from the approval".into()); }
            locked += 1;
        }
        if locked != 1 { return Err("The plan must lock exactly one balance".into()); }
        match outputs.first() {
            Some(NativeOpening::TokenBalance(first)) if first.unlock_height == lock.unlock_height && first.units == lock.units => Ok(()),
            _ => Err("The locked balance must be the first output".into()),
        }
    }
    /// A token transfer signed without lock terms must not lock anything (a stake is only ever signed as a stake).
    /// Same rule as the website's engine (13 Dec): any operation, any token balance or NFT output.
    pub fn refuse_unexpected_lock(&self) -> Result<(), String> {
        if !self.operation_kind { return Ok(()); }
        let bytes = hex::decode(self.intent_hex).map_err(|_| "Invalid native intent")?;
        let intent = NativeIntent::from_bytes(&bytes).map_err(|e| e.to_string())?;
        if intent.output_openings.iter().flatten()
            .any(|o| matches!(o, NativeOpening::TokenBalance(_) | NativeOpening::NftItem(_)) && o.unlock_height() != 0) {
            return Err("This transfer would lock tokens until a later block, which you did not ask for. Nothing was signed.".into());
        }
        Ok(())
    }
}

pub fn verify_lock(plan: &NativeOperationPlan, lock: &ExpectedLock) -> Result<(), String> { LockedPlan::of(plan).verify_lock(lock) }
pub fn refuse_unexpected_lock(plan: &NativeOperationPlan) -> Result<(), String> { LockedPlan::of(plan).refuse_unexpected_lock() }

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn lock_terms_parse_exactly() {
        let ok = json!({"asset_id": "d3".repeat(32), "units": "12500000", "unlock_height": 652433});
        let lock = ExpectedLock::parse(&ok).unwrap();
        assert_eq!(lock.units, 12_500_000);
        assert_eq!(lock.unlock_height, 652_433);
        for bad in [
            json!({"asset_id": "d3".repeat(32), "units": "12500000"}),
            json!({"asset_id": "d3".repeat(32), "units": "12500000", "unlock_height": 652433, "recipient": "o1x"}),
            json!({"asset_id": "D3".repeat(32), "units": "12500000", "unlock_height": 652433}),
            json!({"asset_id": "d3".repeat(32), "units": "0", "unlock_height": 652433}),
            json!({"asset_id": "d3".repeat(32), "units": "012", "unlock_height": 652433}),
            json!({"asset_id": "d3".repeat(32), "units": 12500000, "unlock_height": 652433}),
            json!({"asset_id": "d3".repeat(32), "units": "12500000", "unlock_height": 0}),
            json!({"asset_id": "d3".repeat(32), "units": "12500000", "unlock_height": "652433"}),
        ] {
            assert!(ExpectedLock::parse(&bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn unlock_block_range() {
        assert!(!height_in_range(1000, 1000));
        assert!(height_in_range(1000, 1001));
        assert!(height_in_range(1000, 1000 + MAX_LOCK_BLOCKS));
        assert!(!height_in_range(1000, 1001 + MAX_LOCK_BLOCKS));
        assert!(!height_in_range(u64::MAX - 1, 5));
    }

    use noid_tx::native_assets::{native_creation_id, transition::{NativeContext, NativeInputClaim, NativeOutputClaim}, TokenBalance};
    use noid_tx::{TxInput, TxOutput};

    const ASSET: [u8; 32] = [0xd3; 32];
    fn owner() -> Address { Address([7; 32]) }
    fn other() -> Address { Address([9; 32]) }
    fn balance(owner: Address, units: u64, unlock_height: u64) -> NativeOpening {
        NativeOpening::TokenBalance(TokenBalance { asset: AssetId(ASSET), owner, units, unlock_height })
    }
    /// A real TransferToken intent, built the way the phone's planner builds one: the first native output, then
    /// token change, then NOID change. Returns (intent hex, txid hex).
    fn intent(outputs: Vec<NativeOpening>, operation_asset: [u8; 32]) -> (String, String) {
        let held = balance(owner(), 20_000_000, 0);
        let inputs = vec![
            NativeInputClaim { input: TxInput { slot_index: 10, amount: 0, creation_id: native_creation_id(3).unwrap() }, root: held.root(), opening: Some(held) },
            NativeInputClaim { input: TxInput { slot_index: 11, amount: 1_000_000, creation_id: 5 }, root: owner(), opening: None },
        ];
        let mut claims: Vec<NativeOutputClaim> = outputs.iter().enumerate().map(|(i, o)| NativeOutputClaim {
            output: TxOutput { slot_index: 20 + i as u32, amount: 0, owner: o.root() }, opening: Some(*o),
        }).collect();
        claims.push(NativeOutputClaim { output: TxOutput { slot_index: 30, amount: 991_000, owner: owner() }, opening: None });
        let context = NativeContext { chain: [1; 32], height: 1000, authority: owner(), fee: 9_000 };
        let built = NativeIntent::from_claims(&context, [2; 32], NativeOperation::TransferToken { asset: AssetId(operation_asset) }, inputs, claims).unwrap();
        let txid = hex::encode(built.validate_structure().unwrap().logical_txid.0);
        (hex::encode(built.to_bytes().unwrap()), txid)
    }
    fn plan<'a>(owner_text: &'a str, hex: &'a str, id: &'a str) -> LockedPlan<'a> {
        LockedPlan { owner: owner_text, candidate_height: 1000, operation_kind: true, intent_hex: hex, intent_id: id }
    }
    fn lock(units: u64, h: u64) -> ExpectedLock { ExpectedLock { asset: ASSET, units, unlock_height: h } }

    #[test]
    fn the_approved_lock_passes_and_nothing_else_does() {
        let me = owner().to_bech32();
        let h = 1000 + 7 * BLOCKS_PER_DAY + 33;
        let (hex, id) = intent(vec![balance(owner(), 12_500_000, h), balance(owner(), 7_500_000, 0)], ASSET);
        let p = plan(&me, &hex, &id);
        p.verify_lock(&lock(12_500_000, h)).unwrap();
        assert!(p.refuse_unexpected_lock().is_err(), "a lock never signs as a plain transfer");
        assert!(p.verify_lock(&lock(12_500_001, h)).is_err(), "other amount");
        assert!(p.verify_lock(&lock(12_500_000, h + 1)).is_err(), "other block");
        assert!(p.verify_lock(&ExpectedLock { asset: [0xd4; 32], ..lock(12_500_000, h) }).is_err(), "other token");
        assert!(plan(&me, &hex, &"00".repeat(32)).verify_lock(&lock(12_500_000, h)).is_err(), "txid must match");
        let mut tampered = hex::decode(&hex).unwrap(); let n = tampered.len(); tampered[n - 40] ^= 1;
        assert!(plan(&me, &hex::encode(tampered), &id).verify_lock(&lock(12_500_000, h)).is_err(), "tampered bytes");
        let outside = 1000 + MAX_LOCK_BLOCKS + 1;
        let (far, far_id) = intent(vec![balance(owner(), 12_500_000, outside), balance(owner(), 7_500_000, 0)], ASSET);
        assert!(plan(&me, &far, &far_id).verify_lock(&lock(12_500_000, outside)).is_err(), "too far out");
    }

    #[test]
    fn a_lock_for_someone_else_or_a_second_lock_is_refused() {
        let me = owner().to_bech32();
        let h = 1000 + BLOCKS_PER_DAY;
        let (to_other, id1) = intent(vec![balance(other(), 12_500_000, h), balance(owner(), 7_500_000, 0)], ASSET);
        assert!(plan(&me, &to_other, &id1).verify_lock(&lock(12_500_000, h)).is_err(), "lock at another address");
        let (two, id2) = intent(vec![balance(owner(), 12_500_000, h), balance(owner(), 7_500_000, h)], ASSET);
        assert!(plan(&me, &two, &id2).verify_lock(&lock(12_500_000, h)).is_err(), "change locked too");
        let (second, id3) = intent(vec![balance(owner(), 7_500_000, 0), balance(owner(), 12_500_000, h)], ASSET);
        assert!(plan(&me, &second, &id3).verify_lock(&lock(12_500_000, h)).is_err(), "lock must be the first output");
    }

    #[test]
    fn a_plain_transfer_is_unaffected() {
        let me = owner().to_bech32();
        let (send, id) = intent(vec![balance(other(), 12_500_000, 0), balance(owner(), 7_500_000, 0)], ASSET);
        plan(&me, &send, &id).refuse_unexpected_lock().unwrap();
        assert!(plan(&me, &send, &id).verify_lock(&lock(12_500_000, 1001)).is_err(), "a transfer is not a stake");
    }

    /// The website engine's vector (13 Dec, SDK 6ecef54): its node-style plan of a transfer to self, locked by the
    /// website's recipe, must pass this check exactly; the unlocked plan must not count as a stake.
    #[test]
    fn the_website_vector_matches() {
        let v: serde_json::Value = serde_json::from_str(include_str!("testdata/lock-plan-website-1213.json")).unwrap();
        let op: NativeOperationPlan = serde_json::from_value(v["operation"].clone()).unwrap();
        let units = v["units"].as_str().map(|s| s.parse::<u64>().unwrap()).or(v["units"].as_u64()).unwrap();
        let unlock = v["unlock_height"].as_u64().unwrap();
        let asset = hex32(v["asset_id"].as_str().unwrap()).unwrap();
        let lock = ExpectedLock { asset, units, unlock_height: unlock };
        // The unlocked plan: signs as a transfer, never as a stake.
        LockedPlan::of(&op).refuse_unexpected_lock().unwrap();
        assert!(LockedPlan::of(&op).verify_lock(&lock).is_err());
        // The website's recipe applied to the same plan.
        let mut intent = NativeIntent::from_bytes(&hex::decode(&op.native_plan.unsigned_intent_hex).unwrap()).unwrap();
        let slot = intent.output_openings.iter_mut().flatten().next().unwrap();
        let NativeOpening::TokenBalance(b) = slot else { panic!() };
        let old = NativeOpening::TokenBalance(*b).root();
        b.unlock_height = unlock;
        let new = NativeOpening::TokenBalance(*b).root();
        let mut hits = 0;
        for page in intent.pages.iter_mut() { for out in page.body.outputs.iter_mut() { if out.owner == old { out.owner = new; hits += 1; } } }
        assert_eq!(hits, 1);
        let bytes = intent.to_bytes().unwrap();
        let id = hex::encode(NativeIntent::from_bytes(&bytes).unwrap().validate_structure().unwrap().logical_txid.0);
        let hexed = hex::encode(&bytes);
        let locked = LockedPlan { owner: &op.native_plan.owner, candidate_height: op.native_plan.candidate_height, operation_kind: true, intent_hex: &hexed, intent_id: &id };
        locked.verify_lock(&lock).unwrap();
        assert!(locked.refuse_unexpected_lock().is_err(), "a lock never signs without its terms");
        assert!(locked.verify_lock(&ExpectedLock { unlock_height: unlock + 1, ..lock }).is_err());
    }
}
