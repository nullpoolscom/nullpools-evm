import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const protocolDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function readVerifiedManifest(fileName, expectedNetwork, expectedStatus) {
  try {
    const value = JSON.parse(readFileSync(path.join(protocolDir, "deployments", fileName), "utf8"));
    return value.deploymentManifestVersion === 1
      && value.network === expectedNetwork
      && value.deploymentStatus === expectedStatus
      ? value
      : null;
  } catch {
    return null;
  }
}

const robinhoodManifest = readVerifiedManifest(
  "robinhood-4663.json",
  "robinhood-mainnet",
  "bytecode_verified",
);
const starknetManifest = readVerifiedManifest(
  "starknet-mainnet.json",
  "starknet-mainnet",
  "configuration_verified",
);
const defaultKeystoreDirectory = path.join(os.homedir(), ".foundry", "keystores");
let defaultKeystoreFiles = [];
try {
  defaultKeystoreFiles = readdirSync(defaultKeystoreDirectory).filter((file) => {
    try {
      return statSync(path.join(defaultKeystoreDirectory, file)).isFile();
    } catch {
      return false;
    }
  });
} catch {
  defaultKeystoreFiles = [];
}
const canDeriveEvmAdmin = Boolean(
  process.env.ROBINHOOD_DEPLOYER_PRIVATE_KEY?.trim()
    || process.env.ETH_KEYSTORE_ACCOUNT?.trim()
    || process.env.ETH_KEYSTORE?.trim()
    || defaultKeystoreFiles.length === 1,
);
const generatedSettings = {
  NULLPOOLS_ADMIN: robinhoodManifest?.admin ?? (canDeriveEvmAdmin ? "configured-deployer-signer" : undefined),
  NULLPOOLS_TREASURY: robinhoodManifest?.treasury
    ?? (process.env.NULLPOOLS_TREASURY?.trim() || undefined),
  NULLPOOLS_VAULT: robinhoodManifest?.crossChainVault,
  NULLPOOLS_STARKNET_ENDPOINT: starknetManifest?.endpoint,
  NULLPOOLS_STARKNET_OPERATOR_ACCOUNT: starknetManifest?.operator,
  NULLPOOLS_STARKNET_SERVICE_ACCOUNT: starknetManifest?.serviceAccount,
  NULLPOOLS_STARKNET_PRIVACY_POOL_ADDRESS: starknetManifest?.privacyPool,
  NULLPOOLS_STARKNET_OAPP: starknetManifest?.oapp,
  NULLPOOLS_STARKNET_NULLTOKEN_FACTORY: starknetManifest?.nullTokenFactory,
  NULLPOOLS_FACTORY_ADDRESS: robinhoodManifest?.factory,
  NULLPOOLS_MARKET_REGISTRY_ADDRESS: robinhoodManifest?.registry,
  NULLPOOLS_ROUTER: robinhoodManifest?.router,
  VITE_NULLPOOLS_FACTORY: robinhoodManifest?.factory,
  VITE_NULLPOOLS_ROUTER: robinhoodManifest?.router,
  VITE_NULLPOOLS_MARKET_REGISTRY: robinhoodManifest?.registry,
  VITE_NULLPOOLS_FEE_DISTRIBUTOR: robinhoodManifest?.feeDistributor,
  VITE_NULLPOOLS_CROSS_CHAIN_VAULT: robinhoodManifest?.crossChainVault,
  VITE_NULLPOOLS_DEPLOYMENT_BLOCK: robinhoodManifest?.deploymentBlock,
  VITE_NULLPOOLS_CROSS_CHAIN_VAULT_DEPLOYMENT_BLOCK: robinhoodManifest?.deploymentBlock,
};

const groups = [
  {
    name: "Robinhood Chain",
    settings: [
      { key: "ROBINHOOD_RPC_URL", kind: "public RPC URL", stage: "rpc" },
      { key: "ROBINHOOD_DEPLOYER_PRIVATE_KEY", kind: "secret (or Foundry keystore)", stage: "contract deployment" },
      { key: "NULLPOOLS_ADMIN", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_TREASURY", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_KYBER_ROUTER", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_KYBER_SPENDER", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_MATCHA_ROUTER", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_MATCHA_SPENDER", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_EVM_DVN", kind: "deployed address", stage: "worker deployment" },
      { key: "NULLPOOLS_EVM_EXECUTOR", kind: "deployed address", stage: "worker deployment" },
    ],
  },
  {
    name: "Starknet",
    settings: [
      { key: "STARKNET_RPC_URL", kind: "RPC URL; secret if provider-authenticated", stage: "rpc" },
      { key: "NULLPOOLS_STARKNET_NETWORK", kind: "public value (mainnet)", stage: "predeployment" },
      { key: "NULLPOOLS_ROBINHOOD_CHAIN_ID", kind: "public value (4663)", stage: "predeployment" },
      { key: "NULLPOOLS_STARKNET_OPERATOR_ACCOUNT", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_STARKNET_OPERATOR_PRIVATE_KEY", kind: "secret", stage: "predeployment" },
      { key: "NULLPOOLS_STARKNET_ENDPOINT", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_STARKNET_NATIVE_TOKEN", kind: "public address", stage: "predeployment" },
      { key: "NULLPOOLS_STARKNET_SERVICE_ACCOUNT", kind: "deployed account address", stage: "asset registration and STRK20 credit" },
      { key: "NULLPOOLS_STARKNET_SERVICE_PRIVATE_KEY", kind: "secret", stage: "asset registration and STRK20 credit" },
      { key: "NULLPOOLS_STARKNET_PRIVACY_POOL_ADDRESS", kind: "deployed address", stage: "STRK20 proof verification and private-swap callback" },
      { key: "NULLPOOLS_STARKNET_DVN", kind: "deployed address", stage: "worker deployment" },
      { key: "NULLPOOLS_STARKNET_EXECUTOR", kind: "deployed address", stage: "worker deployment" },
      { key: "NULLPOOLS_STARKNET_CONFIRMATIONS", kind: "public policy value", stage: "LayerZero configuration" },
    ],
  },
  {
    name: "LayerZero",
    settings: [
      { key: "NULLPOOLS_STARKNET_OAPP_PEER", kind: "public bytes32 peer", stage: "post-deployment" },
      { key: "NULLPOOLS_STARKNET_OAPP_EVM_PEER", kind: "public EVM peer", stage: "post-deployment" },
      { key: "NULLPOOLS_RH_CONFIRMATIONS", kind: "public policy value", stage: "LayerZero configuration" },
      { key: "NULLPOOLS_LZ_MAX_MESSAGE_SIZE", kind: "public policy value", stage: "LayerZero configuration" },
      { key: "NULLPOOLS_VAULT", kind: "deployed EVM address", stage: "post-deployment" },
    ],
  },
  {
    name: "STRK20 and credit worker",
    settings: [
      { key: "NULLPOOLS_AVNU_PAYMASTER_API_KEY", kind: "secret", stage: "sponsored Starknet transactions" },
      { key: "NULLPOOLS_STARKNET_PRIVACY_POOL_ADDRESS", kind: "public address", stage: "credit verification" },
      { key: "NULLPOOLS_STRK_ACCOUNT_CLASS_HASH", kind: "public class hash", stage: "managed-account creation" },
      { key: "NULLPOOLS_STARKNET_OAPP", kind: "deployed address", stage: "post-deployment" },
      { key: "NULLPOOLS_STARKNET_NULLTOKEN_FACTORY", kind: "deployed address", stage: "post-deployment" },
      { key: "NULLPOOLS_ROUTER", kind: "deployed EVM address", stage: "post-deployment" },
      { key: "NULLPOOLS_FACTORY_ADDRESS", kind: "deployed EVM address", stage: "asset registration" },
      { key: "NULLPOOLS_MARKET_REGISTRY_ADDRESS", kind: "deployed EVM address", stage: "asset registration" },
    ],
  },
  {
    name: "Browser addresses (post-deployment)",
    settings: [
      { key: "VITE_NULLPOOLS_FACTORY", kind: "public address", stage: "post-deployment" },
      { key: "VITE_NULLPOOLS_ROUTER", kind: "public address", stage: "post-deployment" },
      { key: "VITE_NULLPOOLS_MARKET_REGISTRY", kind: "public address", stage: "post-deployment" },
      { key: "VITE_NULLPOOLS_FEE_DISTRIBUTOR", kind: "public address", stage: "post-deployment" },
      { key: "VITE_NULLPOOLS_CROSS_CHAIN_VAULT", kind: "public address", stage: "post-deployment" },
      { key: "VITE_NULLPOOLS_DEPLOYMENT_BLOCK", kind: "public block number", stage: "post-deployment" },
      { key: "VITE_NULLPOOLS_CROSS_CHAIN_VAULT_DEPLOYMENT_BLOCK", kind: "public block number", stage: "post-deployment" },
    ],
  },
  {
    name: "Application and quote services",
    settings: [
      { key: "NULLPOOLS_STRK_KEY_ENCRYPTION_KEY_V1", kind: "secret", stage: "managed privacy-account encryption" },
      { key: "ZEROX_API_KEY", kind: "secret", stage: "0x/Matcha executable quotes" },
      { key: "VITE_REOWN_PROJECT_ID", kind: "public project ID", stage: "wallet connection UI" },
    ],
  },
];

const missing = [];
const rpcFailures = [];
for (const group of groups) {
  console.log(`\n${group.name}`);
  for (const setting of group.settings) {
    const generatedValue = generatedSettings[setting.key];
    const configuredValue = Boolean(process.env[setting.key]?.trim());
    const foundryAlternative = setting.key === "ROBINHOOD_DEPLOYER_PRIVATE_KEY" && canDeriveEvmAdmin;
    const present = Boolean(configuredValue || generatedValue || foundryAlternative);
    const source = !configuredValue && generatedValue
      ? " (deployment manifest)"
      : !configuredValue && foundryAlternative
        ? " (Foundry keystore)"
        : "";
    console.log(`  ${present ? "PRESENT" : "MISSING"}${source}  ${setting.key}  [${setting.kind}; ${setting.stage}]`);
    if (!present) missing.push({ ...setting, group: group.name });
  }
}

const evmSignerConfigured = Boolean(
  process.env.ROBINHOOD_DEPLOYER_PRIVATE_KEY?.trim()
    || process.env.ETH_KEYSTORE_ACCOUNT?.trim()
    || process.env.ETH_KEYSTORE?.trim()
    || defaultKeystoreFiles.length === 1,
);
console.log("\nRobinhood deployment signer");
console.log(
  `  ${evmSignerConfigured ? "PRESENT" : "MISSING"}  ROBINHOOD_DEPLOYER_PRIVATE_KEY or Foundry keystore`,
);

async function checkRpc(label, endpoint, method, expectedChainId) {
  if (!endpoint?.trim()) return;
  try {
    const response = await fetch(endpoint, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params: [] }),
      signal: AbortSignal.timeout(15_000),
    });
    const payload = await response.json();
    const chainId = payload?.result;
    const ok = response.ok && !payload?.error && chainId?.toLowerCase() === expectedChainId;
    console.log(`${label} RPC: ${ok ? "OK" : "FAILED"}${chainId ? ` (chain ID ${chainId})` : ""}`);
    if (!ok) rpcFailures.push(label);
  } catch (error) {
    console.log(`${label} RPC: UNREACHABLE (${error?.name ?? "Error"})`);
    rpcFailures.push(label);
  }
}

if (process.argv.includes("--check-rpc")) {
  await Promise.all([
    checkRpc(
      "Robinhood Mainnet",
      process.env.ROBINHOOD_RPC_URL || "https://rpc.mainnet.chain.robinhood.com",
      "eth_chainId",
      "0x1237",
    ),
    checkRpc(
      "Starknet Mainnet",
      process.env.STARKNET_RPC_URL,
      "starknet_chainId",
      "0x534e5f4d41494e",
    ),
  ]);
} else {
  console.log("\nRPC connectivity checks: skipped (pass --check-rpc to run)");
}

const gates = [
  "NULLPOOLS_ENABLE_MAINNET_DEPLOYMENT",
  "NULLPOOLS_ENABLE_STARKNET_DEPLOYMENT",
  "NULLPOOLS_LZ_APPLY",
  "NULLPOOLS_STARKNET_CONFIG_APPLY",
  "NULLPOOLS_LZ_OPEN_PEER",
  "NULLPOOLS_MAINNET_LIFECYCLE_VERIFIED",
  "NULLPOOLS_STRK20_CREDIT_WORKER_ENABLED",
];
const openGates = gates.filter((key) => process.env[key] === "1" || process.env[key]?.toLowerCase() === "true");

console.log(`\nMissing settings: ${missing.length}`);
console.log(`RPC checks failed: ${rpcFailures.length ? rpcFailures.join(", ") : "none"}`);
console.log(`Live-write gates open: ${openGates.length ? openGates.join(", ") : "none"}`);
if (openGates.length) {
  console.error("Refusing readiness: live-write gates must remain closed until lifecycle verification is complete.");
  process.exitCode = 2;
} else if (rpcFailures.length) {
  process.exitCode = 2;
} else if (process.argv.includes("--strict") && missing.length) {
  process.exitCode = 1;
}
