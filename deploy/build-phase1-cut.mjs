#!/usr/bin/env node
// Builds (and optionally rehearses on an anvil fork) the Phase 1 Liquid Mining Quick Wins cut manifest.
//
// Usage:
//   forge build
//   # 1. Generate calldata for predicted addresses from owner's current nonce:
//   node deploy/build-phase1-cut.mjs --first-nonce <nonce> [--unlock-fee-bps 500]
//   # 2. Regenerate diamondCut calldata from already-deployed facet addresses:
//   node deploy/build-phase1-cut.mjs \
//     --deposit-facet 0x.. --mining-pass-facet 0x.. --boost-facet 0x.. \
//     --unlock-facet 0x.. --fee-collector-facet 0x.. [--unlock-fee-bps 500]
//   # 3. Rehearse every step on an anvil fork of live Avalanche and write deploy/phase1-quick-wins-manifest.json:
//   node deploy/build-phase1-cut.mjs --rehearse --fork-block <block> --write
//
// Enforces that:
//   - None of the 10 retired Season 40 selectors or newly retired setPendingWithdrawals (0x04da60a5) are restored.
//   - SeasonStartFacet (0x0a2aeabc) remains pinned to 0x2AFdb8E86eD460eaCF81b36C0CD7974158b60a7E
//     so PermissionlessSeasonScheduler continues operating uninterrupted.
//   - SeasonClaimFacet and WithdrawFacet remain intact.
//   - setUnlockFee(unlockFeeBps) executes BEFORE diamondCut so Instant Exit activates immediately at the target fee
//     (zero transition window at the legacy 10% rate).
//   - Total live selector count transitions cleanly from 83 -> 89 (Remove 1, Replace 9, Add 7), dynamically verified on-chain.
//   - Fresh `forge build` runs during rehearsal and every deployed facet's runtimeCodeKeccak matches compiledRuntimeKeccak.
//   - Manifest is only written when all post-checks pass and (unless --allow-dirty) the entire git repo is clean.

import { execFileSync, spawn } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import net from "node:net";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const ZERO = "0x0000000000000000000000000000000000000000";

const C = {
  chainId: 43114,
  diamond: "0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B",
  owner: "0xCf00c1ac6D26d52054ec89bE6e093F2E270D61d9",
  // Protected live facets that must NOT be replaced
  seasonStartFacet: "0x2AFdb8E86eD460eaCF81b36C0CD7974158b60a7E",
  seasonClaimFacet: "0x89Be1278165AF8609532b07368172B7886321Ada",
  withdrawFacet: "0x242fA236ecf6a3dc24482BC14aDeE44AC50C91C1",
  legacyFeeCollectorFacet: "0x712235bD196D29Ed170ED50a971A6413cD65096c",
};

const SEL = {
  // DepositFacetV3
  deposit: "0xb6b55f25", // deposit(uint256) — Replace
  purchaseAndDeposit: "0x00000000", // resolved via cast sig below — Add
  purchaseAndDepositWithMaxFee: "0x00000000", // resolved via cast sig below — Add
  // MiningPassFacetV2
  purchase: "0xefef39a1", // purchase(uint256) — Replace
  purchaseWithMaxFee: "0x00000000", // resolved via cast sig below — Add
  getMiningPassFee: "0x675f4b76", // getMiningPassFee(address,uint256) — Replace
  miningPassOf: "0xfe315a13", // miningPassOf(address) — Replace
  // BoostFacetV3
  claimBoost: "0x502d2967", // claimBoost(uint256) — Replace
  // UnlockFacetV2
  unlock: "0x6198e339", // unlock(uint256) — Replace
  cooldownPeriod: "0x6e99d52f", // COOLDOWN_PERIOD() — Replace
  getUnlockFee: "0x00000000", // resolved via cast sig below — Add
  unlockWithMaxFee: "0x00000000", // resolved via cast sig below — Add
  // FeeCollectorFacetV2
  collectBoostFees: "0xb2e07cf4", // collectBoostFees() — Replace
  collectUnlockFees: "0x238e2b2b", // collectUnlockFees() — Replace
  collectMiningPassFees: "0x00000000", // resolved via cast sig below — Add
  collectPendingFees: "0x00000000", // resolved via cast sig below — Add
  // Protected live selectors
  startNewSeasonFunded: "0x0a2aeabc",
  withdrawUnlocked: "0x6fcd112b",
  claim: "0xddd5e1b2",
  claimBatch: "0x3cc6db73",
  claimPrincipal: "0xf400c743",
  getClaimable: "0xb961cbe1",
  // Removed in this cut
  setPendingWithdrawals: "0x04da60a5",
};

const RETIRED_SEASON40 = [
  "0xdf409589", // startNewSeason(uint256)
  "0x36a4a844", // startNewSeasonWithDuration(uint256,uint8)
  "0x560cf6f5", // startNewSeasonWithEndTimestamp(uint256,uint256)
  "0xbc67f25f", // claimTokensForSeason()
  "0x275b629e", // setSeasonEndTimestamp(uint256,uint256)
  "0x4784f6bc", // setCurrentSeasonId(uint256)
  "0x5c1624ab", // changeBoostPoints(address[],uint256[])
  "0x7d74bef8", // returnPrincipal(address[])
  "0x16890b2a", // automatedClaim(uint256,address)
  "0x59dff494", // automatedClaimBatch(uint256,address[])
];

const ALL_RETIRED = [...RETIRED_SEASON40, SEL.setPendingWithdrawals];

const argv = process.argv.slice(2);
const flag = (n) => argv.includes(n);
const opt = (n, d) => {
  const i = argv.indexOf(n);
  return i >= 0 ? argv[i + 1] : d;
};

const cast = (...args) => execFileSync("cast", args, { encoding: "utf8", maxBuffer: 64 << 20 }).trim();
const lower = (a) => a.toLowerCase();
const artifact = (file, name) => JSON.parse(readFileSync(join(ROOT, "out", file, `${name}.json`), "utf8"));

// Resolve new selectors directly via cast sig to guarantee zero typos
SEL.purchaseAndDeposit = cast("sig", "purchaseAndDeposit(uint256,uint256)");
SEL.purchaseAndDepositWithMaxFee = cast("sig", "purchaseAndDepositWithMaxFee(uint256,uint256,uint256)");
SEL.purchaseWithMaxFee = cast("sig", "purchaseWithMaxFee(uint256,uint256)");
SEL.getUnlockFee = cast("sig", "getUnlockFee()");
SEL.unlockWithMaxFee = cast("sig", "unlockWithMaxFee(uint256,uint256)");
SEL.collectMiningPassFees = cast("sig", "collectMiningPassFees()");
SEL.collectPendingFees = cast("sig", "collectPendingFees(address,address)");

function verifyArtifactSelectors(art, expectedSelectors, name) {
  const actual = new Set(Object.values(art.methodIdentifiers || {}).map((s) => `0x${s.toLowerCase()}`));
  for (const sel of expectedSelectors) {
    if (!actual.has(sel.toLowerCase())) {
      throw new Error(`${name} artifact missing expected selector ${sel}`);
    }
    if (ALL_RETIRED.includes(sel.toLowerCase())) {
      throw new Error(`${name} attempts to route retired selector ${sel}`);
    }
  }
  if (actual.size !== expectedSelectors.length) {
    throw new Error(
      `${name} selector mismatch: artifact has ${actual.size} selectors (${[...actual].join(",")}), manifest routes ${expectedSelectors.length}`
    );
  }
}

function creationData() {
  const dep = artifact("DepositFacetV3.sol", "DepositFacetV3");
  const mp = artifact("MiningPassFacetV2.sol", "MiningPassFacetV2");
  const bst = artifact("BoostFacetV3.sol", "BoostFacetV3");
  const unl = artifact("UnlockFacetV2.sol", "UnlockFacetV2");
  const fee = artifact("FeeCollectorFacetV2.sol", "FeeCollectorFacetV2");

  verifyArtifactSelectors(dep, [SEL.deposit, SEL.purchaseAndDeposit, SEL.purchaseAndDepositWithMaxFee], "DepositFacetV3");
  verifyArtifactSelectors(mp, [SEL.purchase, SEL.purchaseWithMaxFee, SEL.getMiningPassFee, SEL.miningPassOf], "MiningPassFacetV2");
  verifyArtifactSelectors(bst, [SEL.claimBoost], "BoostFacetV3");
  verifyArtifactSelectors(unl, [SEL.unlock, SEL.cooldownPeriod, SEL.getUnlockFee, SEL.unlockWithMaxFee], "UnlockFacetV2");
  verifyArtifactSelectors(
    fee,
    [SEL.collectBoostFees, SEL.collectUnlockFees, SEL.collectMiningPassFees, SEL.collectPendingFees],
    "FeeCollectorFacetV2"
  );

  return {
    depositFacet: { data: dep.bytecode.object, artifact: dep },
    miningPassFacet: { data: mp.bytecode.object, artifact: mp },
    boostFacet: { data: bst.bytecode.object, artifact: bst },
    unlockFacet: { data: unl.bytecode.object, artifact: unl },
    feeCollectorFacet: { data: fee.bytecode.object, artifact: fee },
  };
}

function buildCutTuples(a) {
  // FacetCutAction: Add = 0, Replace = 1, Remove = 2
  const entries = [
    // Replace existing selectors (9)
    { facet: a.DEPOSIT_FACET, action: 1, selectors: [SEL.deposit] },
    { facet: a.MINING_PASS_FACET, action: 1, selectors: [SEL.purchase, SEL.getMiningPassFee, SEL.miningPassOf] },
    { facet: a.BOOST_FACET, action: 1, selectors: [SEL.claimBoost] },
    { facet: a.UNLOCK_FACET, action: 1, selectors: [SEL.unlock, SEL.cooldownPeriod] },
    { facet: a.FEE_COLLECTOR_FACET, action: 1, selectors: [SEL.collectBoostFees, SEL.collectUnlockFees] },
    // Add new selectors (7)
    { facet: a.DEPOSIT_FACET, action: 0, selectors: [SEL.purchaseAndDeposit, SEL.purchaseAndDepositWithMaxFee] },
    { facet: a.MINING_PASS_FACET, action: 0, selectors: [SEL.purchaseWithMaxFee] },
    { facet: a.UNLOCK_FACET, action: 0, selectors: [SEL.getUnlockFee, SEL.unlockWithMaxFee] },
    { facet: a.FEE_COLLECTOR_FACET, action: 0, selectors: [SEL.collectMiningPassFees, SEL.collectPendingFees] },
    // Remove setPendingWithdrawals (1)
    { facet: ZERO, action: 2, selectors: [SEL.setPendingWithdrawals] },
  ];

  // Safety invariant check before encoding (covers Add, Replace, and Remove)
  for (const e of entries) {
    for (const sel of e.selectors) {
      const normalized = sel.toLowerCase();
      if (normalized === SEL.startNewSeasonFunded) {
        throw new Error("Cut attempted to modify or remove protected SeasonStartFacet selector");
      }
      if (e.action !== 2 && ALL_RETIRED.includes(normalized)) {
        throw new Error(`Cut attempted to add/replace retired selector ${sel}`);
      }
    }
  }
  return entries;
}

function cutCalldata(a) {
  const entries = buildCutTuples(a);
  const encoded = "[" + entries.map((e) => `(${e.facet},${e.action},[${e.selectors.join(",")}])`).join(",") + "]";
  return cast("calldata", "diamondCut((address,uint8,bytes4[])[],address,bytes)", encoded, ZERO, "0x");
}

const PH = {
  DEPOSIT_FACET: "0xd3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3",
  MINING_PASS_FACET: "0xabababababababababababababababababababab",
  BOOST_FACET: "0xb3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3",
  UNLOCK_FACET: "0x0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c",
  FEE_COLLECTOR_FACET: "0xf2f2f2f2f2f2f2f2f2f2f2f2f2f2f2f2f2f2f2f2",
};

function template(data) {
  let t = data;
  for (const [k, v] of Object.entries(PH)) t = t.split(v.slice(2)).join(`{{${k}}}`);
  return t;
}

function buildSteps(addr, unlockFeeBps) {
  const cd = creationData();
  const step = (s) => ({ value: "0", from: C.owner, ...s });
  const withTemplate = (fn) => ({ data: fn(addr), dataTemplate: template(fn(PH)) });
  return {
    cd,
    steps: [
      step({ key: "deployDepositFacetV3", description: "Deploy DepositFacetV3 (pause enforcement + atomic purchaseAndDeposit / purchaseAndDepositWithMaxFee)", to: null, data: cd.depositFacet.data }),
      step({ key: "deployMiningPassFacetV2", description: "Deploy MiningPassFacetV2 (pause enforcement + final-day deposit cutoff + purchaseWithMaxFee + nonReentrant + SafeERC20)", to: null, data: cd.miningPassFacet.data }),
      step({ key: "deployBoostFacetV3", description: "Deploy BoostFacetV3 (pause enforcement + nonReentrant + SafeERC20)", to: null, data: cd.boostFacet.data }),
      step({ key: "deployUnlockFacetV2", description: "Deploy UnlockFacetV2 (Instant Exit 0h wait + getUnlockFee + unlockWithMaxFee + WithdrawUnlockedVPND event + settled guard + SafeERC20)", to: null, data: cd.unlockFacet.data }),
      step({ key: "deployFeeCollectorFacetV2", description: "Deploy FeeCollectorFacetV2 (collectMiningPassFees + collectPendingFees(receiver,token) + SafeERC20)", to: null, data: cd.feeCollectorFacet.data }),
      step({
        key: "setUnlockFee",
        description: `setUnlockFee(${unlockFeeBps}) — sets unlock fee to ${Number(unlockFeeBps) / 100}% (${unlockFeeBps} bps) BEFORE activating UnlockFacetV2 so Instant Exit has zero 10% transition window`,
        to: C.diamond,
        data: cast("calldata", "setUnlockFee(uint256)", String(unlockFeeBps)),
      }),
      step({
        key: "diamondCut",
        description:
          "diamondCut: Replace 9 (deposit, purchase, getMiningPassFee, miningPassOf, claimBoost, unlock, COOLDOWN_PERIOD, collectBoostFees, collectUnlockFees), Add 7 (purchaseAndDeposit, purchaseAndDepositWithMaxFee, purchaseWithMaxFee, getUnlockFee, unlockWithMaxFee, collectMiningPassFees, collectPendingFees), Remove 1 (setPendingWithdrawals 0x04da60a5). Preserves SeasonStartFacet, SeasonClaimFacet, WithdrawFacet and never restores any retired Season 40 selector.",
        to: C.diamond,
        ...withTemplate((a) => cutCalldata(a)),
      }),
    ],
  };
}

function postChecks(key, a, unlockFeeBps) {
  const d = C.diamond;
  const chk = (to, sig, args, expected) => ({ kind: "call", to, call: sig, args, expected, cast: `cast call ${to} "${sig}" ${args.join(" ")}`.trim() });
  const slotChk = (to, slot, expectedHex) => ({
    kind: "storage",
    to,
    slot: String(slot),
    expected: expectedHex,
    cast: `cast storage ${to} ${slot}`,
  });
  switch (key) {
    case "setUnlockFee":
      return [slotChk(d, 6, `0x${BigInt(unlockFeeBps).toString(16).padStart(64, "0")}`)];
    case "diamondCut":
      return [
        chk(d, "facetAddress(bytes4)(address)", [SEL.deposit], a.DEPOSIT_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.purchaseAndDeposit], a.DEPOSIT_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.purchaseAndDepositWithMaxFee], a.DEPOSIT_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.purchase], a.MINING_PASS_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.purchaseWithMaxFee], a.MINING_PASS_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.getMiningPassFee], a.MINING_PASS_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.miningPassOf], a.MINING_PASS_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.claimBoost], a.BOOST_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.unlock], a.UNLOCK_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.cooldownPeriod], a.UNLOCK_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.getUnlockFee], a.UNLOCK_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.unlockWithMaxFee], a.UNLOCK_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.collectBoostFees], a.FEE_COLLECTOR_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.collectUnlockFees], a.FEE_COLLECTOR_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.collectMiningPassFees], a.FEE_COLLECTOR_FACET),
        chk(d, "facetAddress(bytes4)(address)", [SEL.collectPendingFees], a.FEE_COLLECTOR_FACET),
        // Protected facets unchanged
        chk(d, "facetAddress(bytes4)(address)", [SEL.startNewSeasonFunded], C.seasonStartFacet),
        chk(d, "facetAddress(bytes4)(address)", [SEL.withdrawUnlocked], C.withdrawFacet),
        chk(d, "facetAddress(bytes4)(address)", [SEL.claim], C.seasonClaimFacet),
        chk(d, "facetAddress(bytes4)(address)", [SEL.claimBatch], C.seasonClaimFacet),
        chk(d, "facetAddress(bytes4)(address)", [SEL.claimPrincipal], C.seasonClaimFacet),
        chk(d, "facetAddress(bytes4)(address)", [SEL.getClaimable], C.seasonClaimFacet),
        // All 11 retired selectors return address(0)
        ...ALL_RETIRED.map((sel) => chk(d, "facetAddress(bytes4)(address)", [sel], ZERO)),
        chk(d, "COOLDOWN_PERIOD()(uint256)", [], "0"),
        chk(d, "getUnlockFee()(uint256)", [], String(unlockFeeBps)),
        chk(d, "owner()(address)", [], C.owner),
      ];
    default:
      return [];
  }
}

function runCheck(rpc, c) {
  if (c.kind === "storage") {
    const got = cast("storage", c.to, c.slot, "--rpc-url", rpc).split(" ")[0];
    return { got, ok: lower(got) === lower(String(c.expected)) };
  }
  const got = cast("call", c.to, c.call, ...c.args, "--rpc-url", rpc).split(" ")[0];
  return { got, ok: lower(got) === lower(String(c.expected)) };
}

function countLiveSelectors(rpc) {
  const raw = cast("call", C.diamond, "facets()((address,bytes4[])[])", "--rpc-url", rpc);
  const matches = raw.match(/0x[0-9a-fA-F]{8}(?![0-9a-fA-F])/g) || [];
  return matches.length;
}

function findAvailablePort(requestedPort) {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.on("error", (err) => {
      reject(
        requestedPort
          ? new Error(`Port ${requestedPort} is already in use (${err.message}); refusing to connect to an existing process`)
          : err
      );
    });
    server.listen(requestedPort || 0, "127.0.0.1", () => {
      const addr = server.address();
      const port = typeof addr === "object" && addr ? addr.port : requestedPort;
      server.close(() => resolve(port));
    });
  });
}

async function startAnvil(forkRpc, forkBlock, requestedPort) {
  const port = await findAvailablePort(requestedPort);
  const args = ["--host", "127.0.0.1", "--fork-url", forkRpc, "--port", String(port), "--silent", "--chain-id", String(C.chainId)];
  if (forkBlock) args.push("--fork-block-number", String(forkBlock));
  const p = spawn("anvil", args, { stdio: "ignore" });
  const url = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 120; i++) {
    if (p.exitCode !== null) {
      throw new Error(`spawned anvil exited prematurely with code ${p.exitCode}`);
    }
    try {
      const bn = cast("block-number", "--rpc-url", url);
      if (forkBlock && String(bn) !== String(forkBlock)) {
        p.kill();
        throw new Error(`anvil started at block ${bn}, expected requested fork block ${forkBlock}`);
      }
      return { p, url, port };
    } catch (e) {
      if (e instanceof Error && e.message.includes("expected requested fork block")) throw e;
      await new Promise((r) => setTimeout(r, 500));
    }
  }
  p.kill();
  throw new Error("anvil did not start");
}

async function rehearse(forkRpc, forkBlock, unlockFeeBps) {
  const requestedPort = opt("--port") ? Number(opt("--port")) : 0;
  const { p, url } = await startAnvil(forkRpc, forkBlock, requestedPort);
  try {
    const block = cast("block-number", "--rpc-url", url);
    if (forkBlock && String(block) !== String(forkBlock)) {
      throw new Error(`fork block mismatch: got ${block}, expected ${forkBlock}`);
    }
    const nonce0 = Number(cast("nonce", C.owner, "--rpc-url", url));
    const selectorCountBefore = countLiveSelectors(url);
    cast("rpc", "anvil_impersonateAccount", C.owner, "--rpc-url", url);
    cast("rpc", "anvil_setBalance", C.owner, "0x56BC75E2D63100000", "--rpc-url", url);

    const predicted = {
      DEPOSIT_FACET: cast("compute-address", C.owner, "--nonce", String(nonce0)).split(" ").pop(),
      MINING_PASS_FACET: cast("compute-address", C.owner, "--nonce", String(nonce0 + 1)).split(" ").pop(),
      BOOST_FACET: cast("compute-address", C.owner, "--nonce", String(nonce0 + 2)).split(" ").pop(),
      UNLOCK_FACET: cast("compute-address", C.owner, "--nonce", String(nonce0 + 3)).split(" ").pop(),
      FEE_COLLECTOR_FACET: cast("compute-address", C.owner, "--nonce", String(nonce0 + 4)).split(" ").pop(),
    };
    const { cd, steps } = buildSteps(predicted, unlockFeeBps);
    const artByKey = {
      deployDepositFacetV3: cd.depositFacet,
      deployMiningPassFacetV2: cd.miningPassFacet,
      deployBoostFacetV3: cd.boostFacet,
      deployUnlockFacetV2: cd.unlockFacet,
      deployFeeCollectorFacetV2: cd.feeCollectorFacet,
    };
    const out = [];
    let failures = 0;
    let selectorCountAfter = selectorCountBefore;
    if (selectorCountBefore !== 83) {
      failures++;
      process.stderr.write(`ERROR: expected 83 live selectors before cut, got ${selectorCountBefore}\n`);
    }
    for (const [i, s] of steps.entries()) {
      const estArgs = ["estimate", "--from", C.owner, "--rpc-url", url];
      const sendArgs = ["send", "--unlocked", "--from", C.owner, "--rpc-url", url, "--json"];
      const est = s.to === null ? cast(...estArgs, "--create", s.data) : cast(...estArgs, s.to, s.data);
      const receipt = JSON.parse(s.to === null ? cast(...sendArgs, "--create", s.data) : cast(...sendArgs, s.to, s.data));
      if (receipt.status !== "0x1") throw new Error(`step ${i + 1} ${s.key} reverted on fork`);
      const nonce = nonce0 + i;
      const r = { step: i + 1, ...s, nonce, gasEstimate: Number(est), gasUsedOnFork: Number(receipt.gasUsed), txSizeBytes: (s.data.length - 2) / 2 };
      if (s.to === null) {
        r.expectedCreatedAddress = receipt.contractAddress;
        const code = cast("code", receipt.contractAddress, "--rpc-url", url);
        r.runtimeCodeKeccak = cast("keccak", code);
        r.runtimeCodeSize = (code.length - 2) / 2;
        const art = artByKey[s.key].artifact;
        r.compiledRuntimeKeccak = cast("keccak", art.deployedBytecode.object);
        r.runtimeHashMatchesCompiled = lower(r.runtimeCodeKeccak) === lower(r.compiledRuntimeKeccak);
        if (!r.runtimeHashMatchesCompiled) {
          failures++;
          process.stderr.write(
            `ERROR: ${s.key} runtime hash mismatch: on-chain ${r.runtimeCodeKeccak} != compiled ${r.compiledRuntimeKeccak}\n`
          );
        }
      }
      r.postChecks = postChecks(s.key, predicted, unlockFeeBps).map((c) => {
        const res = runCheck(url, c);
        if (!res.ok) failures++;
        return { ...c, forkResult: res.got, forkOk: res.ok };
      });
      if (s.key === "diamondCut") {
        selectorCountAfter = countLiveSelectors(url);
        const expectedAfter = selectorCountBefore - 1 + 7;
        const countOk = selectorCountAfter === expectedAfter;
        if (!countOk) failures++;
        r.postChecks.push({
          kind: "call",
          to: C.diamond,
          call: "facets() selector count",
          args: [],
          expected: String(expectedAfter),
          cast: `cast call ${C.diamond} "facets()((address,bytes4[])[])"`,
          forkResult: String(selectorCountAfter),
          forkOk: countOk,
        });
      }
      out.push(r);
      process.stderr.write(`step ${i + 1} ${s.key}: est ${est} used ${receipt.gasUsed}\n`);
    }
    return { block, nonce0, predicted, steps: out, failures, selectorCountBefore, selectorCountAfter };
  } finally {
    p.kill();
  }
}

async function main() {
  const unlockFeeBps = Number(opt("--unlock-fee-bps", "500"));
  if (!Number.isInteger(unlockFeeBps) || unlockFeeBps < 0 || unlockFeeBps > 500) {
    throw new Error(`invalid --unlock-fee-bps: ${unlockFeeBps} (must be integer 0..500 bps for Phase 1 Instant Exit)`);
  }

  if (flag("--rehearse")) {
    const outPath = opt("--out", join(ROOT, "deploy/phase1-quick-wins-manifest.json"));
    const relOutPath = relative(ROOT, outPath);
    const dirtyLines = execFileSync("git", ["-C", ROOT, "status", "--porcelain"], { encoding: "utf8" })
      .split("\n")
      .map((line) => line.trimEnd())
      .filter((line) => line.length > 0)
      .filter((line) => line.slice(3) !== relOutPath);
    if (flag("--write") && dirtyLines.length > 0 && !flag("--allow-dirty")) {
      throw new Error(
        `Refusing to --write manifest from dirty git repository (commit all source/config/dependency changes first, or pass --allow-dirty):\n${dirtyLines.join("\n")}`
      );
    }

    // Always rebuild artifacts from the checked-out commit so stale out/ binaries cannot be certified
    execFileSync("forge", ["build"], { cwd: ROOT, stdio: "inherit" });

    const forkRpc = opt("--fork-rpc", "https://avalanche-mainnet.gateway.tenderly.co");
    const r = await rehearse(forkRpc, opt("--fork-block"), unlockFeeBps);
    const gitCommit = execFileSync("git", ["-C", ROOT, "rev-parse", "HEAD"], { encoding: "utf8" }).trim();
    const manifest = {
      name: "VaporFi Liquid Mining Phase 1 Quick Wins",
      chainId: C.chainId,
      signer: C.owner,
      generatedAt: new Date().toISOString(),
      unlockFeeBps,
      selectors: {
        active: SEL,
        retired: ALL_RETIRED,
        verifiedCountBefore: r.selectorCountBefore,
        verifiedCountAfter: r.selectorCountAfter,
      },
      rehearsal: {
        forkRpcHost: (() => {
          try {
            return new URL(forkRpc).host;
          } catch {
            return "custom-rpc";
          }
        })(),
        forkBlock: Number(r.block),
        ownerNonceAtFork: r.nonce0,
        failures: r.failures,
      },
      build: {
        gitCommitAtGeneration: gitCommit,
        gitRepoClean: dirtyLines.length === 0,
        rebuiltBeforeRehearsal: true,
        solc: "0.8.18",
        optimizer: true,
        optimizerRuns: 1000000,
      },
      placeholders: PH,
      constants: C,
      transactions: r.steps.map(({ key, ...s }) => ({ id: key, ...s })),
    };
    const shouldWrite = flag("--write") && r.failures === 0;
    if (shouldWrite) {
      writeFileSync(outPath, JSON.stringify(manifest, null, 2) + "\n");
    } else if (flag("--write") && r.failures > 0) {
      process.stderr.write(`ERROR: refusing to write manifest because rehearsal had ${r.failures} failure(s)\n`);
    }
    console.log(
      JSON.stringify(
        {
          forkBlock: r.block,
          nonce0: r.nonce0,
          selectorCountBefore: r.selectorCountBefore,
          selectorCountAfter: r.selectorCountAfter,
          predicted: r.predicted,
          failures: r.failures,
          wrote: shouldWrite ? outPath : null,
        },
        null,
        2
      )
    );
    process.exit(r.failures === 0 ? 0 : 1);
  }

  let a;
  if (opt("--deposit-facet")) {
    a = {
      DEPOSIT_FACET: opt("--deposit-facet"),
      MINING_PASS_FACET: opt("--mining-pass-facet"),
      BOOST_FACET: opt("--boost-facet"),
      UNLOCK_FACET: opt("--unlock-facet"),
      FEE_COLLECTOR_FACET: opt("--fee-collector-facet"),
    };
    for (const [k, v] of Object.entries(a)) {
      if (!/^0x[0-9a-fA-F]{40}$/.test(v || "")) throw new Error(`missing/invalid ${k}`);
    }
  } else {
    const firstRaw = opt("--first-nonce");
    if (firstRaw === undefined || !/^\d+$/.test(firstRaw)) {
      throw new Error(
        "Refusing to assume nonce 0: pass explicit --first-nonce <ownerNonce>, all five --*-facet addresses, or --rehearse"
      );
    }
    const first = Number(firstRaw);
    a = {
      DEPOSIT_FACET: cast("compute-address", C.owner, "--nonce", String(first)).split(" ").pop(),
      MINING_PASS_FACET: cast("compute-address", C.owner, "--nonce", String(first + 1)).split(" ").pop(),
      BOOST_FACET: cast("compute-address", C.owner, "--nonce", String(first + 2)).split(" ").pop(),
      UNLOCK_FACET: cast("compute-address", C.owner, "--nonce", String(first + 3)).split(" ").pop(),
      FEE_COLLECTOR_FACET: cast("compute-address", C.owner, "--nonce", String(first + 4)).split(" ").pop(),
    };
  }
  const { steps } = buildSteps(a, unlockFeeBps);
  console.log(JSON.stringify({ addresses: a, unlockFeeBps, transactions: steps.map((s, i) => ({ step: i + 1, id: s.key, from: s.from, to: s.to, value: s.value, data: s.data })) }, null, 2));
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
