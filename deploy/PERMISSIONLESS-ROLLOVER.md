# Permissionless season rollover

Status: implementation and local verification only. This contract is not deployed or authorized on Avalanche. No automation service has been enabled.

The legacy monthly GitHub workflow in this patch has no schedule or deployer-key access. Its manual entry explains the replacement and exits with an error. Merge that change before enabling the replacement worker so the removed-selector job does not keep running.

## Fixed policy

`PermissionlessSeasonScheduler` is an ordinary, non-upgradeable contract with one state-changing entry point: `startNextSeason()`. Anyone can call it. It has no owner, configuration setters, arbitrary forwarding, withdrawals, token approvals or payable functions. The diamond owner authorizes the contract once; calling wallets need only AVAX for gas.

The first automatic launch is season 42:

- Strictly after December 1, 2026 at 00:00 UTC (`1796083200`). The first valid timestamp is `1796083201`.
- At or before December 3, 2026 at 00:00 UTC (`1796256000`).
- Ends January 1, 2027 at 00:00 UTC (`1798761600`).
- Funds exactly `12663340934172882384089` base units, or `12,663.340934172882384089` VAPE.

Each later season opens at the preceding scheduled end, has the same 48-hour launch window, and ends at the following UTC calendar month boundary. A missed window stops the scheduler permanently until an owner-led recovery replaces it. It does not shift dates, skip season IDs, backdate starts, or mint catch-up allocations. Actual season start is the launch transaction's block time.

The reward recurrence is `floor(previousReward * 99587830 / 100000000)`, a 0.41217% reduction. It is anchored to the amount actually minted for season 41: `12715751446911618000000`. This deliberately replaces JavaScript floating-point arithmetic; the difference from the previous script is a tiny fraction of a token and must be treated as an explicit rounding policy, not bit-for-bit compatibility with that script.

The 48-hour window leaves at least 26 days in the shortest month and at least 26 days between the latest permitted launch and the earliest next launch. It therefore fits the existing 7–40 day remaining-duration bounds and 20-day minimum mint interval. The existing controller still enforces its per-season and lifetime caps. Allocation exhaustion stops minting; this scheduler cannot increase either cap.

## Authorization and trust

The scheduler is authorized, but its only external write is the predetermined `startNewSeasonFunded(reward, end)` call to the fixed diamond. It cannot expose the other permissions associated with `authorized[address]` to callers. Reentrancy is guarded, state advances before the external call, and any failed mint or postcondition rolls back both scheduler and diamond state.

Before and after a launch it checks the diamond's season ID, reward and end date, and the controller's last funded season and amount. It pins the existing start facet. An unexpected direct launch or start-facet replacement stops operation. It also respects the diamond's pause flag and its own authorization. Payouts remain independent and permissionless through the existing claim facet.

The diamond owner still controls upgrades and authorization. Existing authorized wallets retain their existing powers until explicitly revoked. This addition removes the need for privileged automation; it does not remove governance trust. Audit authorized addresses separately before deciding which old roles to revoke. Do not revoke unrelated fee-collection roles automatically.

## Build and rehearse

```sh
forge build --skip test --skip script
AVALANCHE_RPC_URL=https://avalanche-mainnet.gateway.tenderly.co \
  forge test --match-path test/foundry/fork/PermissionlessSeasonScheduler.t.sol -vv
python3 deploy/build-permissionless.py
```

The fork fixture is Avalanche block 99169031, after season 41 was funded. Tests cover exact funding from an unprivileged caller, duplicate calls, launch boundaries, missed months, year/leap-month dates, reward decay, pause/revocation, failed funding, unexpected direct starts and the absence of forwarding/value-entry paths. A provider with historical state is required.

`deploy/permissionless-manifest.json` contains the creation transaction, runtime hash, deployment gas estimate and exact first-season policy. Its builder simulates contract creation and requires the resulting runtime to match the local compiler artifact. It never signs or sends.

### Verification recorded November 2, 2026

- All 10 scheduler fork tests passed, including 256 launch-delay fuzz cases and 16 consecutive calendar months.
- The actual worker passed six integration checks against historical block 99166959: discovery and gas splitting for 71 owed wallets, owner-wallet rejection, real local payouts and an empty retry, early/runtime rejection, exact season 42 funding once, and missed-window rejection.
- Solidity build and formatting, API build and typechecking, worker lint/format checks, and CLI execution guards passed. A read-only mainnet payout sweep found no outstanding batches.
- Contract creation was simulated at block 99169977 and returned the expected runtime. All signed or impersonated test transactions executed only on local forks. Historical reads used a throttled read-only archive RPC relay because public endpoints rate-limited direct requests.

## Deploy and activate

1. Review the source, tests, rounding and missed-window policy. Obtain independent contract review before production activation; a passing fork rehearsal is not an audit.
2. Rebuild and regenerate the manifest against fresh chain state. Deployment requires season 41 to still be current with its expected funding and end date.
3. Use Rabby to deploy the manifest's `deployment` transaction. The `to` field is absent because this is contract creation. No value or token approval is required.
4. Take the new address from the mined receipt. Verify deployed bytecode against the manifest's `runtimeHash`, confirm `nextSeason()` returns the season 42 policy above, and publish verified source using the exact compiler settings in the artifact.
5. From the diamond owner, call `authorize(newSchedulerAddress)` on `0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B`. Verify `authorized(newSchedulerAddress) == true`.
6. Configure the unprivileged worker with this address and runtime hash. Run both commands in simulation mode before enabling scheduled execution.

No cut, replacement emissions controller, minter change or new token allowance is needed. Do not authorize a scheduler address inferred from a nonce or copied from a test fork.

To stop future launches, the diamond owner calls `unAuthorize(schedulerAddress)` or pauses the diamond. If a window was missed, investigate, decide the recovery calendar and rewards explicitly, and deploy a reviewed replacement anchored to that state. There is intentionally no public rescue or catch-up function.
