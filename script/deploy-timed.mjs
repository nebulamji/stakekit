// Deploys TimedStakeVault over a coin's StakeKit vault, signing in-process (the key never reaches a command line).
//   DEPLOYER_KEY_FILE=~/deployer.json UNDERLYING=0x… node script/deploy-timed.mjs     (file holds {"privateKey": "0x…"})
// Needs `forge build` first and viem (VIEM=path to a viem install, default ./node_modules/viem).
import {readFileSync, existsSync} from 'node:fs';
import {homedir} from 'node:os';
const V = process.env.VIEM || './node_modules/viem';
if (!existsSync(V)) throw Error('Set VIEM to a viem install');
const {createPublicClient, createWalletClient, http, encodeDeployData} = await import(V + '/_esm/index.js');
const {privateKeyToAccount} = await import(V + '/_esm/accounts/index.js');

const RPC = process.env.RPC || 'https://rpc.mainnet.chain.robinhood.com';
const CONTRACT = process.env.CONTRACT || 'TimedStakeVault';
const ARGS = process.env.ARGS ? JSON.parse(process.env.ARGS) : [process.env.UNDERLYING];
if (CONTRACT === 'TimedStakeVault' && !/^0x[0-9a-fA-F]{40}$/.test(ARGS[0] || '')) throw Error('UNDERLYING=<the coin\'s StakeKit vault>');
const art = JSON.parse(readFileSync(`out/${CONTRACT}.sol/${CONTRACT}.json`, 'utf8'));
const account = privateKeyToAccount(JSON.parse(readFileSync(process.env.DEPLOYER_KEY_FILE.replace(/^~/, homedir()), 'utf8')).privateKey);
const chain = {id: 4663, name: 'Robinhood Chain', nativeCurrency: {name: 'Ether', symbol: 'ETH', decimals: 18}, rpcUrls: {default: {http: [RPC]}}};
const pub = createPublicClient({chain, transport: http(RPC, {timeout: 30_000})});
const data = encodeDeployData({abi: art.abi, bytecode: art.bytecode.object, args: ARGS});
// The node checks gas x maxFee against the balance before it accepts the tx: estimate, then a tight 15% / 20% margin.
const gas = await pub.estimateGas({account: account.address, data}) * 115n / 100n;
const maxFeePerGas = (await pub.getBlock()).baseFeePerGas * 12n / 10n;
const hash = await createWalletClient({account, chain, transport: http(RPC, {timeout: 60_000})})
  .sendTransaction({data, gas, maxFeePerGas, maxPriorityFeePerGas: 0n});
const r = await pub.waitForTransactionReceipt({hash, timeout: 180_000});
if (r.status !== 'success' || !r.contractAddress) throw Error(`deploy failed: ${hash}`);
const read = fn => pub.readContract({address: r.contractAddress, abi: art.abi, functionName: fn});
console.log(JSON.stringify({contract: CONTRACT, address: r.contractAddress, tx: hash, block: Number(r.blockNumber), deployer: account.address, args: ARGS,
  coin: await read('coin'), quote: await read('quote')}, null, 1));
