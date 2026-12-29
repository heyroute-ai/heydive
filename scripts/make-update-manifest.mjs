#!/usr/bin/env node
// Writes the signed latest.json that both apps read to find a new version. Runs with node or bun.
//   Create a key pair:  node scripts/make-update-manifest.mjs keygen <private-key.pem>
//   Sign a release:     UPDATE_SIGNING_KEY="$(cat key.pem)" node scripts/make-update-manifest.mjs sign <version> <dir> <out.json>
// <dir> holds the release packages. The signature covers the exact payload bytes.
import crypto from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'

const PACKAGES = {
  'macos-arm64': 'HeyDive-macos-arm64.zip',
  'windows-x86_64': 'HeyDive-windows-x86_64.zip',
}

/** The 32 raw bytes both apps embed, without the DER wrapper. */
const rawPublicKey = (key) =>
  crypto.createPublicKey(key).export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64')

const [command, ...args] = process.argv.slice(2)
if (command === 'keygen' && args.length === 1) {
  const { privateKey } = crypto.generateKeyPairSync('ed25519')
  fs.writeFileSync(args[0], privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600, flag: 'wx' })
  console.log(rawPublicKey(privateKey))
} else if (command === 'sign' && args.length === 3) {
  const [version, dir, out] = args
  if (!/^\d+\.\d+\.\d+$/.test(version)) throw new Error(`bad version: ${version}`)
  if (!process.env.UPDATE_SIGNING_KEY) throw new Error('UPDATE_SIGNING_KEY is not set')
  const key = crypto.createPrivateKey(process.env.UPDATE_SIGNING_KEY)
  const files = {}
  for (const [platform, name] of Object.entries(PACKAGES)) {
    const data = fs.readFileSync(path.join(dir, name))
    files[platform] = { name, size: data.length, sha256: crypto.createHash('sha256').update(data).digest('hex') }
  }
  const payload = Buffer.from(JSON.stringify({ version, files }))
  const signature = crypto.sign(null, payload, key).toString('base64')
  fs.writeFileSync(out, JSON.stringify({ payload: payload.toString('base64'), signature }) + '\n')
  console.log(`signed ${version} for public key ${rawPublicKey(key)}`)
} else {
  console.error('usage: make-update-manifest.mjs keygen <private-key.pem> | sign <version> <dir> <out.json>')
  process.exit(2)
}
