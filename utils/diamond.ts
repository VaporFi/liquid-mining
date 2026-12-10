import {
  BaseContract,
  Contract,
  ZeroAddress,
  Fragment,
  FunctionFragment,
} from 'ethers'
import { ethers } from 'hardhat'
import { IDiamondLoupe } from '../typechain-types'
import Safe from '@safe-global/protocol-kit'
import { MetaTransactionData } from '@safe-global/safe-core-sdk-types'

export type FacetCut = {
  facetAddress: string
  action: number
  functionSelectors: string[]
}

export enum FacetCutAction {
  Add = 0,
  Replace = 1,
  Remove = 2,
}

/**
 * Permanently retired selectors from the Season 40 relaunch and Phase 1 cut.
 * No generic upgrade helper may re-add or replace any of these selectors.
 */
export const RETIRED_SELECTORS: ReadonlySet<string> = new Set([
  '0xdf409589', // startNewSeason(uint256)
  '0x36a4a844', // startNewSeasonWithDuration(uint256,uint8)
  '0x560cf6f5', // startNewSeasonWithEndTimestamp(uint256,uint256)
  '0xbc67f25f', // claimTokensForSeason()
  '0x275b629e', // setSeasonEndTimestamp(uint256,uint256)
  '0x4784f6bc', // setCurrentSeasonId(uint256)
  '0x5c1624ab', // changeBoostPoints(address[],uint256[])
  '0x7d74bef8', // returnPrincipal(address[])
  '0x16890b2a', // automatedClaim(uint256,address)
  '0x59dff494', // automatedClaimBatch(uint256,address[])
  '0x04da60a5', // setPendingWithdrawals(address,address,uint256)
])

/**
 * Selectors whose facet address is pinned by external contracts (e.g. PermissionlessSeasonScheduler)
 * and must not be replaced or removed by generic upgrade scripts.
 */
export const PROTECTED_SELECTORS: ReadonlySet<string> = new Set([
  '0x0a2aeabc', // startNewSeasonFunded(uint256,uint256) — pinned in PermissionlessSeasonScheduler
])

/**
 * Explicit active facet set for the current release (Season 40 + Phase 1 Quick Wins).
 * Generic deploy/upgrade helpers use this list instead of blindly scanning src/facets/.
 */
export const RELEASE_FACETS: readonly string[] = [
  'AuthorizationFacet',
  'BoostFacetV3',
  'DepositFacetV3',
  'DiamondLoupeFacet',
  'DiamondManagerFacet',
  'FeeCollectorFacetV2',
  'MiningPassFacetV2',
  'OwnershipFacet',
  'PausationFacet',
  'SeasonClaimFacet',
  'SeasonStartFacet',
  'UnlockFacetV2',
  'WithdrawFacet',
]

/**
 * Superseded legacy facet contract names that must never be routed back onto the live diamond
 * through generic single-facet upgrade scripts.
 */
export const LEGACY_FACET_NAMES: ReadonlySet<string> = new Set([
  'BoostFacet',
  'BoostFacetV2',
  'ClaimFacet',
  'DepositFacet',
  'DepositFacetV2',
  'FeeCollectorFacet',
  'MiningPassFacet',
  'PrincipalReturnFacet',
  'UnlockFacet',
])

export function assertAllowedFacetName(facetName: string): void {
  const normalizedName = (
    facetName.includes(':') ? facetName.split(':').pop() ?? facetName : facetName
  ).trim()
  if (LEGACY_FACET_NAMES.has(normalizedName)) {
    throw new Error(
      `Refusing to route superseded legacy facet "${facetName}". Use the active release facet or an explicit reviewed cut manifest.`
    )
  }
}

export function assertSafeDiamondCut(cut: FacetCut[]): void {
  for (const entry of cut) {
    for (const rawSelector of entry.functionSelectors) {
      const selector = rawSelector.toLowerCase()
      if (
        (entry.action === FacetCutAction.Replace ||
          entry.action === FacetCutAction.Remove) &&
        PROTECTED_SELECTORS.has(selector)
      ) {
        throw new Error(
          `Refusing diamondCut: selector ${selector} is protected (pinned by PermissionlessSeasonScheduler) and must not be replaced or removed`
        )
      }
      if (entry.action === FacetCutAction.Remove) continue
      if (RETIRED_SELECTORS.has(selector)) {
        throw new Error(
          `Refusing diamondCut: selector ${selector} is permanently retired and must not be restored`
        )
      }
    }
  }
}

export function getSelectors(contract: BaseContract): string[] {
  const selectors: string[] = []
  contract.interface.forEachFunction((func) => {
    selectors.push(func.selector)
  })
  return selectors
}

export async function addOrReplaceFacets(
  facets: BaseContract[],
  diamondAddress: string,
  initContract: string = ZeroAddress,
  initData = '0x',
  safe?: Safe
): Promise<void> {
  const loupe = <IDiamondLoupe>(
    await ethers.getContractAt('IDiamondLoupe', diamondAddress)
  )

  const cut: FacetCut[] = []
  let introducesInstantExit = false
  for (const f of facets) {
    const replaceSelectors = []
    const addSelectors = []
    const facetAddress = await f.getAddress()

    const selectors = getSelectors(f)
    if (f.interface.getFunction('unlockWithMaxFee')) {
      introducesInstantExit = true
    }

    for (const s of selectors) {
      if (RETIRED_SELECTORS.has(s.toLowerCase())) {
        // Skip retired selectors on facets like DiamondManagerFacet when deriving candidate cuts;
        // assertSafeDiamondCut still enforces the denylist on the final cut.
        continue
      }
      const addr = await loupe.facetAddress(s.toString())

      if (addr === ZeroAddress) {
        addSelectors.push(s)
        continue
      }

      if (addr.toLowerCase() !== facetAddress.toLowerCase()) {
        if (PROTECTED_SELECTORS.has(s.toLowerCase())) {
          // Leave scheduler-pinned selectors untouched during bulk upgrades
          continue
        }
        replaceSelectors.push(s)
      }
    }

    if (replaceSelectors.length) {
      cut.push({
        facetAddress,
        action: FacetCutAction.Replace,
        functionSelectors: replaceSelectors,
      })
    }
    if (addSelectors.length) {
      cut.push({
        facetAddress,
        action: FacetCutAction.Add,
        functionSelectors: addSelectors,
      })
    }
  }

  // Remove any retired selectors that are still routed on-chain (e.g. setPendingWithdrawals)
  const routedRetiredSelectors: string[] = []
  for (const retiredSelector of RETIRED_SELECTORS) {
    const addr = await loupe.facetAddress(retiredSelector)
    if (addr !== ZeroAddress) {
      routedRetiredSelectors.push(retiredSelector)
    }
  }
  if (routedRetiredSelectors.length) {
    cut.push({
      facetAddress: ZeroAddress,
      action: FacetCutAction.Remove,
      functionSelectors: routedRetiredSelectors,
    })
  }

  // Guard: never activate Instant Exit (UnlockFacetV2) while unlockFee (AppStorage slot 6) is above 5% (500 bps).
  // Read storage slot 6 directly because getUnlockFee() is not yet routed on a pre-cut diamond.
  if (introducesInstantExit) {
    const rawSlot = await ethers.provider.getStorage(diamondAddress, 6)
    const currentUnlockFee = BigInt(rawSlot)
    if (currentUnlockFee > 500n) {
      throw new Error(
        `Refusing diamondCut that routes Instant Exit (UnlockFacetV2) while unlockFee is ${currentUnlockFee.toString()} bps (> 500 bps). Call setUnlockFee(500) before cutting UnlockFacetV2 or execute deploy/phase1-quick-wins-manifest.json.`
      )
    }
  }

  if (!cut.length) {
    console.log('No facets to add or replace.')
    return
  }

  console.log('Adding/Replacing facet(s)...', diamondAddress, cut)
  await doCut(diamondAddress, cut, initContract, initData, safe)

  console.log('Done.')
}

export async function addFacets(
  facets: BaseContract[],
  diamondAddress: string,
  initContract: string = ZeroAddress,
  initData = '0x'
): Promise<void> {
  const cut = []
  for (const f of facets) {
    const selectors = getSelectors(f).filter(
      (s) => !RETIRED_SELECTORS.has(s.toLowerCase())
    )
    if (!selectors.length) continue
    const facetAddress = await f.getAddress()

    cut.push({
      facetAddress,
      action: FacetCutAction.Add,
      functionSelectors: selectors,
    })
  }

  if (!cut.length) {
    console.log('No facets to add or replace.')
    return
  }

  console.log('Adding facet(s)...')
  await doCut(diamondAddress, cut, initContract, initData)

  console.log('Done.')
}

export async function removeFacet(
  selectors: string[],
  diamondAddress: string
): Promise<void> {
  const cut = [
    {
      facetAddress: ZeroAddress,
      action: FacetCutAction.Remove,
      functionSelectors: selectors,
    },
  ]

  console.log('Removing facet...')
  await doCut(diamondAddress, cut, ZeroAddress, '0x')

  console.log('Done.')
}

export async function replaceFacet(
  facet: Contract,
  diamondAddress: string,
  initContract: string = ZeroAddress,
  initData = '0x'
): Promise<void> {
  const selectors = getSelectors(facet)

  const cut = [
    {
      facetAddress: facet.address,
      action: FacetCutAction.Replace,
      functionSelectors: selectors,
    },
  ]

  console.log('Replacing facet...')
  await doCut(diamondAddress, cut, initContract, initData)

  console.log('Done.')
}

async function doCut(
  diamondAddress: string,
  cut: FacetCut[],
  initContract: string,
  initData: string,
  safe?: Safe
): Promise<void> {
  assertSafeDiamondCut(cut)
  const cutter = await ethers.getContractAt('DiamondCutFacet', diamondAddress)
  console.log('Cutting diamond...')

  if (safe) {
    const safeTransactionData: MetaTransactionData = {
      data: cutter.interface.encodeFunctionData('diamondCut', [
        cut,
        initContract,
        initData,
      ]),
      to: diamondAddress,
      value: '0',
    }
    console.log(
      '🚀 ~ safeTransactionData - manually add to Gnosis Safe:',
      safeTransactionData
    )

    return
  }

  const tx = await cutter.diamondCut(cut, initContract, initData)
  const receipt = await tx.wait()
  if (!receipt?.status) {
    throw Error(`Diamond upgrade failed: ${tx.data}`)
  }
}
