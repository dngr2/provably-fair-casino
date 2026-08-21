# Provably-Fair Casino Primitives — the short version

**What.** The first slice of an open-source, provably-fair on-chain casino: a
shared **house-bankroll vault** and two games — **dice** and **coinflip** — on a
**commit-reveal + future-blockhash** randomness pattern.

**Why it's fair.** Every outcome is a public function of a player-committed seed
and a future block hash the house can't predict. The player commits first and
reveals *before* the entropy exists, so the player can't grind or abort losses;
the house has no secret input, so it can't bias anything. Anyone can
re-compute — and verify — any result.

**Why LPs are safe.** The vault is ERC-4626: liquidity providers *become the
house* and share the edge. Solvency is structural — `balance >= reserved` holds
by construction under hard per-bet and aggregate-exposure caps, LPs can never
withdraw funds reserved for open bets, and a game can never pay more than it
reserved. Proven by a stateful invariant: **12,800 calls, 0 reverts,
fail-on-revert on**, and a mutation that breaks solvency makes it fail.

**Honest scope.** This is a **reference implementation** for study and
integration, not an operated gambling service — play-money chips only. The
blockhash RNG is good for low-stakes/reference use; a production system would
swap in a VRF. Deploying it to take real-money public wagers is a
licensing/KYC/AML question that belongs to the deployer, not this code.

**State.** 4 contracts, all well under EIP-170; 61 tests green; `forge fmt`
clean; CI wired.
