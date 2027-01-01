// SPDX-License-Identifier: Apache-2.0
//! The Guardian vault program.
//!
//! Before the deadline the vault key may do exactly four things:
//!   1. ANNOUNCE a withdrawal: a small test payment to the destination. Its
//!      amount, in micro-NOID, is the block at which the withdrawal unlocks.
//!   2. WITHDRAW, once unlocked, to the announced destination only, up to the cap.
//!   3. pay the one approved address at once, out of a fixed pocket. The pocket
//!      refills only when a full countdown withdrawal completes.
//!   4. CLAW BACK: close the vault. The network pays the safe and nobody else.
//! From the deadline only the heir's key may act, and only to close to the heir.
//!
//! Carrying the unlock block in the payment amount keeps an announcement valid
//! over many blocks, and the pocket counts NOID instead of blocks. A rule that
//! stores the current block makes the signed call valid in one single block, and
//! on mainnet such calls were accepted by nodes but never mined.

use noid_core::Block128;
use noid_poseidon2b::primitives::Address;
use noid_tx::experimental_object::{
    integer_program::{
        pack_state, unpack_state, Instruction, Opcode, Operand, Predicate, PredicateSource,
        Register,
    },
    policy::{ANY_PAYOUT_RECIPIENT, CLAIM_CLOSE, CLAIM_CONTINUE, RECOVERY_CLOSE},
    ObjectOpening, ObjectRules, PROGRAM_STEPS,
};

pub mod pay;
pub mod sdk;

/// Unlock value meaning "no withdrawal announced".
pub const IDLE: u64 = u64::MAX;
/// Spare blocks between an announcement being signed and being mined.
pub const DEFAULT_SLACK: u64 = 20;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Terms {
    pub vault_key: Address,
    pub safe: Address,
    /// Paid without a countdown. The safe itself when the owner picks none.
    pub approved: Option<Address>,
    /// With no heir the owner's safe also recovers the vault.
    pub heir: Option<Address>,
    pub deadline: u64,
    pub delay_blocks: u64,
    /// Most that can go to the approved address between two countdowns.
    pub pocket: u64,
    /// 0 makes a sealed vault (Deep lock): the network then refuses every call of
    /// the vault key except closing to the safe. No announcement, no payment.
    pub max_payout: u64,
    pub max_fee: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TermsError {
    KeyIsSafe,
    KeyIsHeir,
    KeyIsApproved,
    EmptyAddress,
    Delay,
    Pocket,
    Deadline,
    Cap,
    Fee,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Idle { pocket_left: u64 },
    Announced { unlock: u64, destination_word: u64 },
}

impl Terms {
    pub fn check(&self, now: u64) -> Result<(), TermsError> {
        let heir = self.heir.unwrap_or(self.safe);
        let approved = self.approved.unwrap_or(self.safe);
        if [self.vault_key, self.safe, heir, approved]
            .iter()
            .any(|a| a.0 == [0; 32])
        {
            return Err(TermsError::EmptyAddress);
        }
        if self.vault_key == self.safe {
            return Err(TermsError::KeyIsSafe);
        }
        if self.vault_key == heir {
            return Err(TermsError::KeyIsHeir);
        }
        if self.vault_key == approved {
            return Err(TermsError::KeyIsApproved);
        }
        if self.delay_blocks == 0 || self.delay_blocks > 1_100_000 {
            return Err(TermsError::Delay);
        }
        if self.pocket > i64::MAX as u64 {
            return Err(TermsError::Pocket);
        }
        if self.deadline <= now.saturating_add(self.delay_blocks) || self.deadline > 100_000_000 {
            return Err(TermsError::Deadline);
        }
        if self.sealed() {
            if self.pocket != 0 || self.approved.is_some() {
                return Err(TermsError::Pocket);
            }
        } else if self.max_payout < self.smallest_withdrawal() {
            return Err(TermsError::Cap);
        }
        if self.max_fee == 0 {
            return Err(TermsError::Fee);
        }
        Ok(())
    }

    pub fn sealed(&self) -> bool {
        self.max_payout == 0
    }

    /// Payments below this are announcements, never withdrawals.
    pub fn smallest_withdrawal(&self) -> u64 {
        self.deadline + self.delay_blocks + 1
    }

    /// Test-payment amount, which is also the unlock block.
    pub fn announcement(&self, tip: u64, slack: u64) -> u64 {
        tip + 1 + slack + self.delay_blocks
    }

    pub fn open(&self, now: u64) -> Result<ObjectOpening, TermsError> {
        self.check(now)?;
        let heir = self.heir.unwrap_or(self.safe);
        Ok(ObjectOpening {
            program: program(
                self.approved.unwrap_or(self.safe),
                self.delay_blocks,
                self.pocket,
                self.smallest_withdrawal(),
            ),
            state: pack_state([IDLE, self.pocket]),
            claim_authority: self.vault_key,
            recovery_authority: heir,
            deadline: self.deadline,
            claim_recipient: self.safe,
            recovery_recipient: heir,
            rules: ObjectRules {
                max_fee: self.max_fee,
                // Always enough left to pay for the claw back.
                min_retained: self.max_fee,
                max_payout: self.max_payout,
                modes: if self.sealed() {
                    CLAIM_CLOSE | RECOVERY_CLOSE
                } else {
                    CLAIM_CONTINUE | CLAIM_CLOSE | RECOVERY_CLOSE | ANY_PAYOUT_RECIPIENT
                },
            },
        })
    }
}

pub fn status(opening: &ObjectOpening) -> Status {
    let [unlock, second] = unpack_state(opening.state);
    if unlock == IDLE {
        Status::Idle {
            pocket_left: second,
        }
    } else {
        Status::Announced {
            unlock,
            destination_word: second,
        }
    }
}

pub fn first_word(address: &Address) -> u64 {
    u64::from_le_bytes(address.0[..8].try_into().unwrap())
}

fn program(
    approved: Address,
    delay: u64,
    pocket: u64,
    smallest_withdrawal: u64,
) -> [[Block128; 2]; PROGRAM_STEPS] {
    use {Opcode::*, Operand as O, Register as R};
    let on = |source| Predicate {
        source,
        inverted: false,
    };
    let (s0, s1) = (on(PredicateSource::Scratch0), on(PredicateSource::Scratch1));
    let word = |i: usize| u64::from_le_bytes(approved.0[i * 8..i * 8 + 8].try_into().unwrap());
    let i = Instruction::new;
    [
        // Scratch1: is this the approved address? (128 bits compared)
        i(Equal, R::Scratch1, O::PayoutOwner0, O::Immediate, word(0)),
        i(Equal, R::Scratch1, O::PayoutOwner1, O::Immediate, word(1)).when(s1),
        // Never while a withdrawal is announced; then out of the pocket.
        i(AssertEqual, R::State0, O::State0, O::Immediate, IDLE).when(s1),
        i(Subtract, R::State1, O::State1, O::Payout, 0).when(s1),
        // Scratch0: any other continuing call. Scratch1: an announcement.
        i(Subtract, R::Scratch0, O::One, O::Scratch1, 0).when(on(PredicateSource::Terminal).not()),
        i(LessThan, R::Scratch1, O::Payout, O::Immediate, smallest_withdrawal)
            .when(on(PredicateSource::HasPayout)),
        // Also refuses a payment to the approved address that is too small.
        i(Subtract, R::Scratch0, O::Scratch0, O::Scratch1, 0),
        // Announce.
        i(AssertEqual, R::State0, O::State0, O::Immediate, IDLE).when(s1),
        i(Add, R::State0, O::Height, O::Immediate, delay).when(s1),
        i(AssertLessOrEqual, R::State0, O::State0, O::Payout, 0).when(s1),
        i(Move, R::State0, O::Payout, O::Zero, 0).when(s1),
        i(Move, R::State1, O::PayoutOwner0, O::Zero, 0).when(s1),
        // Withdraw.
        i(AssertLessOrEqual, R::State0, O::State0, O::Height, 0).when(s0),
        i(AssertEqual, R::State0, O::State1, O::PayoutOwner0, 0).when(s0),
        i(Move, R::State1, O::Immediate, O::Zero, pocket).when(s0),
        i(Move, R::State0, O::Immediate, O::Zero, IDLE).when(s0),
    ]
    .map(Instruction::to_fields)
}
