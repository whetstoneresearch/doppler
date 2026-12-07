import { parseArgs } from 'util';
import { readdir } from 'node:fs/promises';
import { toEventSelector } from 'viem';

type ChainDetails = {
  name: string;
  explorerUrl: string;
  isTestnet: boolean;
}

const supportedChainIds: Record<number, true> = {
  1: true,
  56: true,
  143: true,
  4663: true,
  5042: true,
  8453: true,
  42161: true,
  84532: true,
};

const supportedContractNames: Record<string, true> = {
  Airlock: true,
  AirlockMultisigTestnet: true,
  Bundler: true,
  DN404Factory: true,
  DopplerCreateXDeployer: true,
  DopplerDeployer: true,
  DopplerERC20V1: true,
  DopplerERC20V1Factory: true,
  DopplerHookInitializer: true,
  DopplerHookMigrator: true,
  DopplerLensQuoter: true,
  GovernanceFactory: true,
  LaunchpadGovernanceFactory: true,
  LockableUniswapV3Initializer: true,
  NoOpGovernanceFactory: true,
  NoOpMigrator: true,
  Quoter: true,
  RehypeDopplerHookInitializer: true,
  StreamableFeesLockerV2: true,
  TimelockFactory: true,
  UniswapV2Locker: true,
  UniswapV2MigratorSplit: true,
  UniswapV4Initializer: true,
};

const chains: { [chainId: string]: ChainDetails } = {
  1: {
    name: 'Ethereum Mainnet',
    explorerUrl: 'https://etherscan.io',
    isTestnet: false,
  },
  56: {
    name: 'BNB Smart Chain',
    explorerUrl: 'https://bscscan.com',
    isTestnet: false,
  },
  143: {
    name: 'Monad Mainnet',
    explorerUrl: 'https://monadscan.com',
    isTestnet: false,
  },
  4663: {
    name: 'Robinhood Mainnet',
    explorerUrl: 'https://robinhoodchain.blockscout.com',
    isTestnet: false,
  },
  5042: {
    name: 'Arc Mainnet',
    explorerUrl: 'https://explorer.arc.io',
    isTestnet: false,
  },
  8453: {
    name: 'Base',
    explorerUrl: 'https://basescan.org',
    isTestnet: false,
  },
  42161: {
    name: 'Arbitrum One',
    explorerUrl: 'https://arbiscan.io',
    isTestnet: false,
  },
  84532: {
    name: 'Base Sepolia',
    explorerUrl: 'https://sepolia.basescan.org',
    isTestnet: true,
  },
};

type Transaction = {
  hash: null | `0x${string}`;
  contractName?: null | string;
  transactionType: 'CREATE' | 'CREATE2' | 'CALL';
  contractAddress: `0x${string}`;
  function?: null | string;
  arguments: string[];
  additionalContracts: {
    transactionType: 'CREATE' | 'CREATE2';
    contractName?: null | string;
    address: `0x${string}`;
  }[];
}

type Receipt = {
  status?: string | number;
  transactionHash: `0x${string}`;
  contractAddress?: null | `0x${string}`;
  blockTimestamp?: null | string | number;
  logs?: {
    address: string;
    topics: string[];
    data: string;
    blockTimestamp?: null | string | number;
    removed?: boolean;
  }[];
};

type Broadcast = {
  transactions: Transaction[];
  receipts?: Receipt[];
  pending?: string[];
  commit?: null | string;
  chain: number;
  timestamp: number;
}

type Deployment = {
  contractName: string;
  contractAddress: `0x${string}`;
  hash: null | `0x${string}`;
  arguments: string[];
  commit: null | string;
  timestamp: number;
  source: 'broadcast' | 'manual';
  confirmed?: boolean;
};

type ManualDeployment = Omit<Deployment, 'source' | 'arguments'> & {
  arguments?: string[];
};

type ManualDeployments = {
  [chainId: string]: ManualDeployment[];
};

function shorten(a: string, length: number = 4): string {
  return `${a.slice(0, length + 2)}...${a.slice(-length)}`;
}

// Foundry changed the timestamp from s to ms so we need to handle both cases
function normalizeTimestamp(timestamp: number): number {
  return new Date(timestamp).getFullYear() === 1970 ? timestamp * 1000 : timestamp;
}

function convertTimestamp(timestamp: number): string {
  return new Date(normalizeTimestamp(timestamp)).toUTCString();
}

function generateTable(deployments: Deployment[], chainId: string): string {
  const explorerUrl = chains[chainId].explorerUrl;

  let content = `| Contract | Address | Transaction | Commit |\n`;
  content += '|---|---|---|---|\n';

  deployments.forEach((d) => {
    const transaction = d.hash
      ? `[${shorten(d.hash, 4)}](${explorerUrl}/tx/${d.hash})`
      : '—';
    const commit = d.commit
      ? `[${d.commit}](https://github.com/whetstoneresearch/doppler/commit/${d.commit})`
      : '—';

    content += `| ${d.contractName}`;
    content += ` | [${shorten(d.contractAddress)}](${explorerUrl}/address/${d.contractAddress})`;
    content += ` | ${transaction}`;
    content += ` | ${commit}`;
    content += ` | \n`;
  });

  return content;
}

function isPreferredDeployment(candidate: Deployment, current: Deployment): boolean {
  const candidateTimestamp = normalizeTimestamp(candidate.timestamp);
  const currentTimestamp = normalizeTimestamp(current.timestamp);

  if (candidateTimestamp !== currentTimestamp) {
    return candidateTimestamp > currentTimestamp;
  }

  if (candidate.source !== current.source) {
    return candidate.source === 'broadcast';
  }

  if (candidate.hash !== current.hash) {
    return candidate.hash !== null;
  }

  if (candidate.commit !== current.commit) {
    return candidate.commit !== null;
  }

  return false;
}

function getDeploymentIdentity(deployment: Deployment): string {
  return [
    deployment.contractName,
    deployment.contractAddress.toLowerCase(),
    deployment.hash?.toLowerCase() ?? normalizeTimestamp(deployment.timestamp),
  ].join(':');
}

function dedupeDeployments(deployments: Deployment[]): Deployment[] {
  const dedupedDeployments: { [key: string]: Deployment } = {};
  const confirmedAddresses = new Set(deployments
    .filter((deployment) => deployment.confirmed)
    .map((deployment) => deployment.contractAddress.toLowerCase()));

  deployments.forEach((deployment) => {
    if (!deployment.confirmed && confirmedAddresses.has(deployment.contractAddress.toLowerCase())) {
      return;
    }
    const key = getDeploymentIdentity(deployment);

    const current = dedupedDeployments[key];
    // A later Foundry snapshot is not a later deployment of the same transaction.
    if (!current
      || normalizeTimestamp(deployment.timestamp) < normalizeTimestamp(current.timestamp)
      || (normalizeTimestamp(deployment.timestamp) === normalizeTimestamp(current.timestamp)
        && isPreferredDeployment(deployment, current))
    ) {
      dedupedDeployments[key] = deployment;
    }
  });

  return Object.values(dedupedDeployments);
}

function sortDeploymentsByContractName(deployments: Deployment[]): Deployment[] {
  return [...deployments].sort((a, b) => a.contractName.localeCompare(b.contractName));
}

function getLatestDeployments(deployments: Deployment[]): Deployment[] {
  const latestDeployments: { [key: string]: Deployment } = {};

  deployments.forEach((deployment) => {
    if (!latestDeployments[deployment.contractName]) {
      latestDeployments[deployment.contractName] = deployment;
    } else if (isPreferredDeployment(deployment, latestDeployments[deployment.contractName])) {
      latestDeployments[deployment.contractName] = deployment;
    }
  });

  return Object.values(latestDeployments);
}

function isNonEmptyContractName(contractName: null | string | undefined): contractName is string {
  return typeof contractName === 'string' && contractName.length > 0;
}

function addDeployment(
  deployments: { [chainId: string]: Deployment[] },
  chainId: number | string,
  deployment: Deployment,
): void {
  const normalizedChainId = String(chainId);
  const numericChainId = Number(normalizedChainId);

  if (!Number.isSafeInteger(numericChainId)
    || numericChainId <= 0
    || normalizedChainId !== String(numericChainId)
  ) {
    throw new Error(`Invalid chain ID "${normalizedChainId}"`);
  }

  if (typeof deployment.contractName !== 'string' || deployment.contractName.length === 0) {
    throw new Error(`Invalid contract name for deployment on chain ID ${normalizedChainId}`);
  }

  if (supportedChainIds[numericChainId] !== true
    || supportedContractNames[deployment.contractName] !== true
  ) {
    return;
  }

  if (chains[numericChainId] === undefined) {
    throw new Error(`Missing chain metadata for chain ID ${normalizedChainId}`);
  }

  if (deployments[normalizedChainId] === undefined) {
    deployments[normalizedChainId] = [];
  }

  deployments[normalizedChainId].push(deployment);
}

async function loadManualDeployments(): Promise<ManualDeployments> {
  const manualPath = './deployments/manual.json';
  const manualFile = Bun.file(manualPath);

  if (!(await manualFile.exists())) {
    return {};
  }

  const manualDeployments = await manualFile.json() as ManualDeployments;

  for (const chainId in manualDeployments) {
    if (!Array.isArray(manualDeployments[chainId])) {
      throw new Error(`Expected deployments/manual.json chain ${chainId} to contain an array of deployments`);
    }
  }

  return manualDeployments;
}

const createXAddress = '0xba5ed099633d3b313e4d5f7bdc1305d3c28ba5ed';
const creationEvents: Record<string, true> = {
  [toEventSelector('ContractCreation(address)')]: true,
  [toEventSelector('ContractCreation(address,bytes32)')]: true,
};
const deployedEvent = toEventSelector('Deployed(address,address)');

function addBroadcastDeployments(
  deployments: { [chainId: string]: Deployment[] },
  broadcast: Broadcast,
): void {
  const receipts = broadcast.receipts ?? [];
  const successfulReceipts = receipts.filter((receipt) => Number(receipt.status) === 1);
  const creationReceipts = new Map<string, Receipt>();
  const deployers = new Set(broadcast.transactions
    .filter((transaction) => transaction.function?.startsWith('deployCreate'))
    .map((transaction) => transaction.contractAddress.toLowerCase()));

  for (const receipt of successfulReceipts) {
    if (receipt.contractAddress) {
      creationReceipts.set(receipt.contractAddress.toLowerCase(), receipt);
    }
    for (const log of receipt.logs ?? []) {
      if (log.removed) continue;
      const word = log.address.toLowerCase() === createXAddress && creationEvents[log.topics[0]] === true
        ? log.topics[1]
        : deployers.has(log.address.toLowerCase()) && log.topics[0] === deployedEvent
          ? log.data
          : undefined;
      if (word && /^0x0{24}[0-9a-f]{40}$/i.test(word)) {
        creationReceipts.set(`0x${word.slice(-40)}`.toLowerCase(), receipt);
      }
    }
  }

  for (const transaction of broadcast.transactions) {
    const contracts = [
      ...(transaction.transactionType === 'CREATE' || transaction.transactionType === 'CREATE2'
        ? [{ contractName: transaction.contractName, address: transaction.contractAddress, arguments: transaction.arguments }]
        : []),
      ...(transaction.additionalContracts ?? []).map((additional) => ({
        contractName: additional.contractName, address: additional.address, arguments: [],
      })),
    ];
    // Old CREATE3 artifacts only name the deployment in a subsequent StdConfig call.
    // The config supplies a name, never proof that an address was deployed.
    const isConfig = transaction.function === 'set(string,address)' && transaction.arguments?.length === 2;
    if (isConfig) {
      const [name, address] = transaction.arguments;
      contracts.push({
        contractName: name.split('_').map((part) => part.charAt(0).toUpperCase() + part.slice(1)).join(''),
        address: address as `0x${string}`,
        arguments: [],
      });
    }
    if (!contracts.some((contract) => isNonEmptyContractName(contract.contractName))) continue;

    // Foundry's transactions[].hash can be shuffled. Match creations, not array order
    // or hashes, and carry the parent's receipt to constructor-created children.
    const matches = new Map<string, Receipt>();
    for (const contract of contracts) {
      const receipt = creationReceipts.get(contract.address.toLowerCase());
      if (receipt) matches.set(receipt.transactionHash.toLowerCase(), receipt);
    }
    if (matches.size > 1) {
      console.warn(`Conflicting creation receipts on chain ${broadcast.chain}; skipping transaction ${transaction.hash}`);
      continue;
    }
    let receipt = matches.values().next().value as Receipt | undefined;
    const isCreateX = transaction.contractAddress.toLowerCase() === createXAddress
      || transaction.function?.startsWith('deployCreate');
    if (!receipt && !isCreateX && !isConfig) {
      receipt = successfulReceipts.find((candidate) =>
        candidate.transactionHash.toLowerCase() === transaction.hash?.toLowerCase());
    }
    if (!receipt && (receipts.length > 0 || isConfig)) {
      continue;
    }
    if (!receipt && (!transaction.hash
      || broadcast.pending?.some((hash) => hash.toLowerCase() === transaction.hash?.toLowerCase())
    )) continue;

    // Some RPCs persist an incorrect log.blockTimestamp extension. Only use a
    // receipt-level timestamp, otherwise retain Foundry's broadcast timestamp.
    const blockTimestamp = receipt?.blockTimestamp;
    for (const contract of contracts) {
      if (!isNonEmptyContractName(contract.contractName)) continue;
      addDeployment(deployments, broadcast.chain, {
        contractName: contract.contractName,
        contractAddress: contract.address,
        hash: receipt?.transactionHash ?? transaction.hash,
        arguments: contract.arguments,
        commit: broadcast.commit ?? null,
        timestamp: blockTimestamp == null ? broadcast.timestamp : Number(blockTimestamp),
        source: 'broadcast',
        confirmed: receipt !== undefined,
      });
    }
  }
}

async function generateHistoryLogs(): Promise<void> {
  // First let's find all the broadcast files generated by Foundry
  const broadcastFiles = await readdir('./broadcast', {
    recursive: true,
  });

  // Include latest snapshots too: they may contain receipts absent from older files.
  const jsonFiles = broadcastFiles.filter((file) =>
    file.endsWith('.json') && !file.includes('dry') && !file.startsWith('multi'));

  // Then we're going to iterate over each file to fetch the deployments
  const deployments: { [chainId: string]: Deployment[] } = {};

  for (const file of jsonFiles) {
    const filePath = `./broadcast/${file}`;
    const raw = Bun.file(filePath);
    const broadcast: Broadcast = await raw.json();

    addBroadcastDeployments(deployments, broadcast);
  }

  // Foundry now supports multichain broadcasts but these files must be handled differently
  const multiBroadcastFiles = await readdir('./broadcast/multi', {
    recursive: true,
  });

  const additionalJsonFiles = multiBroadcastFiles
    .filter((file) => file.endsWith('.json') && !file.includes('dry'));

  for (const file of additionalJsonFiles) {
    const filePath = `./broadcast/multi/${file}`;
    const raw = Bun.file(filePath);
    const multi: {
      deployments: Broadcast[];
    } = await raw.json();

    for (const broadcast of multi.deployments) {
      addBroadcastDeployments(deployments, broadcast);
    }
  }

  const manualDeployments = await loadManualDeployments();

  for (const chainId in manualDeployments) {
    manualDeployments[chainId].forEach((deployment) => {
      addDeployment(deployments, chainId, {
        ...deployment,
        hash: deployment.hash ?? null,
        arguments: deployment.arguments ?? [],
        commit: deployment.commit ?? null,
        source: 'manual',
        confirmed: deployment.hash != null,
      });
    });
  }

  for (const chainId in deployments) {
    deployments[chainId] = dedupeDeployments(deployments[chainId]);
  }

  // Now we're going to generate the history logs for each chain
  for (const chainId in deployments) {
    if (deployments[chainId].length === 0) {
      continue;
    }

    let content = `# Deployments on ${chains[chainId].name} (${chainId})\n`;
    let timestamps: { [key: string]: Deployment[] } = {};

    deployments[chainId].forEach((d) => {
      const normalizedTimestamp = normalizeTimestamp(d.timestamp);

      if (!timestamps[normalizedTimestamp]) {
        timestamps[normalizedTimestamp] = [];
      }
      timestamps[normalizedTimestamp].push(d);
    });

    const sortedTimestamps = Object.keys(timestamps).sort((a, b) => Number(b) - Number(a));

    for (const timestamp of sortedTimestamps) {
      const t = timestamps[timestamp];
      content += `### ${convertTimestamp(Number(timestamp))}\n`;
      content += generateTable(t, chainId);
    }

    await Bun.write(`deployments/${chainId}.md`, content);
  }

  // Finally we generate the main Deployments.md file
  const mainnetLabels: string[] = [];
  let mainnetDeployments = '## Mainnet Deployments\n';

  for (const chainId in deployments) {
    if (deployments[chainId].length === 0 || chains[chainId].isTestnet) {
      continue;
    }

    const latestDeployments = sortDeploymentsByContractName(getLatestDeployments(deployments[chainId]));
    mainnetDeployments += `### ${chains[chainId].name} (${chainId})\n`;
    mainnetDeployments += generateTable(latestDeployments, chainId);
    mainnetLabels.push(chains[chainId].name);
  }

  const testnetLabels: string[] = [];
  let testnetDeployments = '## Testnet Deployments\n';

  for (const chainId in deployments) {
    if (deployments[chainId].length === 0 || !chains[chainId].isTestnet) {
      continue;
    }

    const latestDeployments = sortDeploymentsByContractName(getLatestDeployments(deployments[chainId]));
    testnetDeployments += `### ${chains[chainId].name} (${chainId})\n`;
    testnetDeployments += generateTable(latestDeployments, chainId);
    testnetLabels.push(chains[chainId].name);
  }

  await Bun.write(`./Deployments.md`, generateDeploymentsFile(mainnetLabels, mainnetDeployments, testnetLabels, testnetDeployments));

  // Generate JSON file for SDK consumption
  const addressesJson: { [chainId: string]: { [contractName: string]: string } } = {};

  for (const chainId in deployments) {
    if (deployments[chainId].length === 0) {
      continue;
    }

    const latestDeployments = sortDeploymentsByContractName(getLatestDeployments(deployments[chainId]));
    addressesJson[chainId] = {};

    latestDeployments.forEach((deployment) => {
      addressesJson[chainId][deployment.contractName] = deployment.contractAddress;
    });
  }

  await Bun.write(`./Deployments.json`, JSON.stringify(addressesJson, null, 2));
}

function generateDeploymentsFile(mainnetLabels: string[], mainnets: string, testnetLabels: string[], testnets: string): string {
  return `---
icon: pen-field
---

# Contract Addresses

Here are the networks that Doppler is officially deployed to:

- Mainnets: ${mainnetLabels.join(', ')}
- Testnets: ${testnetLabels.join(', ')}

{% hint style="danger" %}
If there are contracts not reflected here but claiming to be instances of Doppler, they are not considered canonical. Use with caution. :rotating_light:
{% endhint %}\n
${mainnets}
${testnets}
`;
}

async function main() {
  const { values } = parseArgs({
    args: Bun.argv,
    options: {
      output: {
        type: 'string',
      },
    },
    strict: true,
    allowPositionals: true,
  });

  switch (values.output) {
    case 'history':
      await generateHistoryLogs();
      break;
    default:
      console.error(`Unknown command: ${values.output}`);
      process.exit(1);
  }
}

main().catch((error) => {
  console.error('Fatal error:', error);
  process.exit(1);
});
