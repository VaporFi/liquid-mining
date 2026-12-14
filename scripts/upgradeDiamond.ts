import { network } from 'hardhat'
import LiquidMiningDiamond from '../deployments/LiquidMiningDiamond.json'
import { deployContract } from '../utils/deployContract'
import { addOrReplaceFacets } from '../utils/diamond'
import getFacets from '../utils/getFacets'

async function main() {
  if (
    network.name === 'avalanche' &&
    process.env.ALLOW_BULK_AVALANCHE_UPGRADE !== '1'
  ) {
    throw new Error(
      'Refusing unreviewed bulk diamond upgrade on avalanche. Use the reviewed Safe cut manifest (deploy/phase1-quick-wins-manifest.json via deploy/build-phase1-cut.mjs) so setUnlockFee(500) and retired-selector removals execute in the required order. Set ALLOW_BULK_AVALANCHE_UPGRADE=1 only if you intentionally want a bulk upgrade.'
    )
  }

  console.log('💎 Upgrading diamond')
  const diamondAddress =
    LiquidMiningDiamond[network.name as keyof typeof LiquidMiningDiamond]
      .address

  // Deploy Facets
  const FacetNames = getFacets(['DiamondCutFacet', 'DiamondLoupeFacet'])

  // const Facets = await Promise.all(
  //   FacetNames.map((name) => deployContract(name))
  // )
  const Facets = []
  for (const name of FacetNames) {
    Facets.push(await deployContract(name))
  }

  // Do diamond cut
  await addOrReplaceFacets(Facets, diamondAddress)
  console.log('✅ Diamond upgraded')
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error)
    process.exit(1)
  })
