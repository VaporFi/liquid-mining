"""Build a wallet-reviewable deployment packet. Read-only RPC; never signs or sends."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--rpc', default='https://avalanche-c-chain-rpc.publicnode.com')
args = parser.parse_args()
artifact = json.loads((ROOT/'out/PermissionlessSeasonScheduler.sol/PermissionlessSeasonScheduler.json').read_text())
creation = artifact['bytecode']['object']
runtime = artifact['deployedBytecode']['object']
owner = '0xCf00c1ac6D26d52054ec89bE6e093F2E270D61d9'

def rpc(method, params):
    body = json.loads(subprocess.check_output([
        'curl', '-sS', '--fail', '--max-time', '30', '-H', 'Content-Type: application/json',
        '--data-binary', '@-', args.rpc,
    ], input=json.dumps({'jsonrpc':'2.0', 'id':1, 'method':method, 'params':params}).encode()))
    if 'error' in body:
        raise RuntimeError(body['error'])
    return body['result']

assert int(rpc('eth_chainId', []), 16) == 43114
block = rpc('eth_getBlockByNumber', ['latest', False])
packet = {'from': owner, 'data': creation, 'value': '0x0', 'chainId': '0xa86a'}
simulated = rpc('eth_call', [packet, block['number']])
assert simulated.lower() == runtime.lower(), 'Constructor simulation did not produce the expected runtime'
gas = int(rpc('eth_estimateGas', [packet]), 16)
runtime_hash = subprocess.check_output(['cast', 'keccak', runtime], text=True).strip()
source = ROOT/'src/emissions/PermissionlessSeasonScheduler.sol'
manifest = {
    'chainId': 43114,
    'forkCheckedAtBlock': int(block['number'], 16),
    'forkCheckedBlockHash': block['hash'],
    'sourceSha256': hashlib.sha256(source.read_bytes()).hexdigest(),
    'runtimeHash': runtime_hash,
    'estimatedDeploymentGas': gas,
    'deployment': packet,
    'authorization': {
        'from': owner,
        'to': '0xAe950fdd0CC79DDE64d3Fffd40fabec3f7ba368B',
        'function': 'authorize(address)',
        'argument': 'Use only the contractAddress from the successful deployment receipt, after checking runtimeHash',
        'value': '0x0',
    },
    'firstSeason': 42,
    'firstRewardWei': '12663340934172882384089',
    'firstLaunchStrictlyAfter': 1796083200,
    'firstLaunchClosesAt': 1796256000,
    'firstSeasonEndsAt': 1798761600,
    'notes': 'No diamond upgrade or token approval. No transaction sent. Authorization is a separate owner transaction.',
}
path = ROOT/'deploy/permissionless-manifest.json'
path.write_text(json.dumps(manifest, indent=2)+'\n')
print(json.dumps({k:v for k,v in manifest.items() if k not in ('deployment', 'authorization')}, indent=2))
print('Wrote', path)
