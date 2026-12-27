// Compares the contracts compiled from this repository with the code deployed on BNB Chain (chain id 56) and on
// BNB Chain Testnet (97).
//
// For every contract in deployments/<chain id>.json: compile output (out/) vs `eth_getCode` at its address.
// Three parts of the runtime code are not decided by the source, and are masked on both sides:
//   - immutables (constructor arguments, written into the code at deployment);
//   - linked library addresses (Poseidon2, PoseidonT3), which are checked separately: each linked address
//     must itself hold the code of that library compiled from this repository;
//   - the CBOR metadata at the end (a hash of the source files including comments and file paths).
// Everything else (every opcode) must be identical.
//
// Usage: forge build && node scripts/check-deployed.mjs [--chain 56|97] [--rpc <url>]   (--rpc needs --chain)
import { readFileSync, readdirSync, existsSync } from 'node:fs'
import { join } from 'node:path'

const NETWORKS = {
  56: { name: 'BNB Chain mainnet', rpc: process.env.BNB_RPC || 'https://bsc-rpc.publicnode.com' },
  97: { name: 'BNB Chain Testnet', rpc: process.env.BNB_TESTNET_RPC || 'https://bsc-testnet-rpc.publicnode.com' },
}
const arg = (name) => (process.argv.includes(name) ? process.argv[process.argv.indexOf(name) + 1] : undefined)
const only = arg('--chain')
if (only !== undefined && !NETWORKS[only]) throw new Error('--chain: 56 or 97')
if (arg('--rpc')) {
  if (!only) throw new Error('--rpc needs --chain')
  NETWORKS[only].rpc = arg('--rpc')
}
if (!existsSync('out')) {
  console.error('No compiled contracts found. Run `npm ci && forge build contracts` in the repository root first.')
  process.exit(1)
}
let RPC

async function getCode(address) {
  for (let i = 0; ; i++) {
    try {
      const r = await fetch(RPC, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_getCode', params: [address, 'latest'] }),
      })
      const j = await r.json()
      if (j.error) throw new Error(j.error.message)
      return j.result.slice(2).toLowerCase()
    } catch (e) {
      if (i >= 3) throw e
      await new Promise((res) => setTimeout(res, 1000 * (i + 1)))
    }
  }
}

/** out/<File>.sol/<Name>.json for a contract name (exactly one artifact must match) */
function artifact(name, file) {
  const hits = file
    ? [file.split('/').pop()].filter((d) => existsSync(join('out', d, `${name}.json`)))
    : readdirSync('out').filter((d) => existsSync(join('out', d, `${name}.json`)))
  if (hits.length !== 1) throw new Error(`${name}: ${hits.length} artifacts`)
  return JSON.parse(readFileSync(join('out', hits[0], `${name}.json`), 'utf8'))
}

/** length in hex chars of the CBOR metadata tail (incl. its 2-byte length) */
const metadataLen = (hex) => (parseInt(hex.slice(-4), 16) + 2) * 2

const IPFS = 'a2646970667358221220' // CBOR {"ipfs": bytes(34)} with the 0x1220 multihash prefix
const results = []
async function check(label, name, address, file) {
  const art = artifact(name, file)
  const dep = art.deployedBytecode
  let compiled = dep.object.replace(/^0x/, '').toLowerCase()
  const chain = await getCode(address)
  const fail = (why) => results.push({ label, name, address, ok: false, why })
  if (!chain) return fail('no code at this address')
  if (compiled.length !== chain.length) return fail(`length differs: compiled ${compiled.length / 2} B, on chain ${chain.length / 2} B`)

  const mask = [] // [start, length] in hex chars
  for (const refs of Object.values(dep.immutableReferences || {})) for (const r of refs) mask.push([r.start * 2, r.length * 2])
  const libs = []
  for (const [file, byName] of Object.entries(dep.linkReferences || {}))
    for (const [lib, refs] of Object.entries(byName))
      for (const r of refs) {
        mask.push([r.start * 2, r.length * 2])
        libs.push({ lib, file, address: '0x' + chain.slice(r.start * 2, (r.start + r.length) * 2) })
      }
  // a library's code starts with PUSH20 <its own address> (call protection), written at deployment
  if (compiled.startsWith('73' + '0'.repeat(40))) mask.push([2, 40])
  // metadata of contracts this one creates (`new X`) is embedded in its code too: mask those IPFS hashes
  for (let i = compiled.indexOf(IPFS); i >= 0; i = compiled.indexOf(IPFS, i + 1)) mask.push([i + IPFS.length, 64])
  const m = metadataLen(compiled)
  if (m !== metadataLen(chain)) return fail('metadata length differs')
  mask.push([compiled.length - m, m])

  const a = compiled.split(''), b = chain.split('')
  for (const [s, l] of mask) for (let i = s; i < s + l; i++) a[i] = b[i] = '0'
  const diff = a.findIndex((c, i) => c !== b[i])
  if (diff >= 0) return fail(`code differs at byte ${Math.floor(diff / 2)}`)
  const exact = compiled.slice(-m) === chain.slice(-m)
  results.push({ label, name, address, ok: true, exact, immutables: Object.keys(dep.immutableReferences || {}).length })

  // each linked library address must hold that library, compiled from this repository
  const seen = new Set()
  for (const l of libs) {
    const k = l.lib + l.address
    if (seen.has(k)) continue
    seen.add(k)
    await check(`${label} → linked ${l.lib}`, l.lib, l.address, l.file)
  }
}

let bad = 0
for (const [chain, net] of Object.entries(NETWORKS)) {
  if (only && only !== chain) continue
  RPC = net.rpc
  results.length = 0
  const { contracts } = JSON.parse(readFileSync(new URL(`../deployments/${chain}.json`, import.meta.url), 'utf8'))
  console.log(`${net.name} (chain id ${chain})`)
  for (const [label, c] of Object.entries(contracts)) await check(label, c.contract, c.address)
  const failed = results.filter((r) => !r.ok).length
  for (const r of results) {
    const line = `${r.ok ? 'OK   ' : 'FAIL '} ${r.label.padEnd(44)} ${r.name.padEnd(24)} ${r.address}`
    console.log(line + (r.ok ? '' : `  ${r.why}`))
  }
  console.log(failed ? `${failed} contract(s) do not match\n` : `All ${results.length} contracts and libraries match the source\n`)
  bad += failed
}
process.exit(bad ? 1 : 0)
