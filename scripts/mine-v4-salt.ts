import { bytesToHex, decodeAbiParameters, encodeAbiParameters, hexToBytes, keccak256, parseAbiParameters, toHex } from 'viem';

const INPUT = parseAbiParameters(
  'address hookDeployer, bytes32 hookInitHash, address tokenFactory, bytes32 tokenInitHash, address numeraire, bool isToken0, uint160 flags, uint256 startSalt',
);
const HOOK_MASK = 0x3fff;
const MAX_SALT = 2_000_000;

function main(): void {
  const args = Bun.argv.slice(2);
  if (args.length !== 1 || !/^0x[0-9a-fA-F]{512}$/.test(args[0])) {
    throw new Error('Expected one ABI-encoded 256-byte hex argument');
  }

  const encoded = args[0] as `0x${string}`;
  const values = decodeAbiParameters(INPUT, encoded);
  if (encodeAbiParameters(INPUT, values).toLowerCase() !== encoded.toLowerCase()) {
    throw new Error('Input must use canonical ABI encoding');
  }
  const [hookDeployer, hookInitHash, tokenFactory, tokenInitHash, numeraire, isToken0, flags, startSalt] = values;
  if (flags > BigInt(HOOK_MASK) || startSalt >= BigInt(MAX_SALT)) {
    throw new Error('Flags must be <= 0x3fff and startSalt must be < 2000000');
  }

  // CREATE2 preimages: 0xff ++ deployer ++ salt32 ++ initHash.
  const hookInput = new Uint8Array(85);
  hookInput[0] = 0xff;
  hookInput.set(hexToBytes(hookDeployer), 1);
  hookInput.set(hexToBytes(hookInitHash), 53);
  const tokenInput = new Uint8Array(85);
  tokenInput[0] = 0xff;
  tokenInput.set(hexToBytes(tokenFactory), 1);
  tokenInput.set(hexToBytes(tokenInitHash), 53);
  const hookView = new DataView(hookInput.buffer);
  const tokenView = new DataView(tokenInput.buffer);
  const requiredFlags = Number(flags);
  const numeraireValue = BigInt(numeraire);

  for (let salt = Number(startSalt); salt < MAX_SALT; salt++) {
    hookView.setUint32(49, salt, false);
    const hookHash = keccak256(hookInput, 'bytes');
    if ((((hookHash[30] << 8) | hookHash[31]) & HOOK_MASK) !== requiredFlags) continue;

    tokenView.setUint32(49, salt, false);
    const asset = BigInt(bytesToHex(keccak256(tokenInput, 'bytes').subarray(12)));
    if (isToken0 ? asset < numeraireValue : asset > numeraireValue) {
      // A bytes32 value is already its complete ABI encoding.
      process.stdout.write(toHex(salt, { size: 32 }));
      return;
    }
  }
  throw new Error('No matching V4 salt below 2000000');
}

try {
  main();
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
}
