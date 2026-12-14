import { RELEASE_FACETS } from './diamond'

// Return the explicit active release facet list (never blindly globbing superseded legacy facets)
function getFacets(omit: string[] = ['DiamondCutFacet']) {
  return RELEASE_FACETS.filter((facet) => !omit.includes(facet))
}

export default getFacets
