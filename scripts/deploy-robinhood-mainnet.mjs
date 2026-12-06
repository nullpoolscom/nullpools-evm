import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { rmSync } from "node:fs";
import { chmod, mkdir, mkdtemp, readFile, readdir, rename, rm, stat, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const protocolDir = path.resolve(scriptDir, "..");
const repoDir = path.resolve(protocolDir, "..");
const candidatePath = path.join(protocolDir, "deployments/robinhood-4663.candidate.json");
const manifestPath = path.join(protocolDir, "deployments/robinhood-4663.json");
let ephemeralSignerDirectory;

function fail(message) {
  console.error(`Mainnet deployment not run: ${message}`);
  process.exit(1);
}

process.on("exit", () => {
  if (ephemeralSignerDirectory) {
    rmSync(ephemeralSignerDirectory, { recursive: true, force: true });
  }
});

const rpcUrl = process.env.ROBINHOOD_ALCHEMY_URL?.trim();
if (!rpcUrl) fail("ROBINHOOD_ALCHEMY_URL is missing.");

const childEnvironment = { ...process.env };
delete childEnvironment.ROBINHOOD_DEPLOYER_PRIVATE_KEY;

const signerArgs = [];
let signerPasswordPath = process.env.ETH_PASSWORD?.trim();
const rawDeployerKey = process.env.ROBINHOOD_DEPLOYER_PRIVATE_KEY?.trim();
if (rawDeployerKey) {
  const normalizedKey = /^0x/i.test(rawDeployerKey)
    ? `0x${rawDeployerKey.slice(2)}`
    : `0x${rawDeployerKey}`;
  if (!/^0x[0-9a-fA-F]{64}$/.test(normalizedKey)) {
    fail("ROBINHOOD_DEPLOYER_PRIVATE_KEY must contain one 32-byte hex private key.");
  }

  ephemeralSignerDirectory = await mkdtemp(path.join(tmpdir(), "nullpools-rh-signer-"));
  await chmod(ephemeralSignerDirectory, 0o700);
  const accountName = `nullpools-rh-${process.pid}-${randomBytes(4).toString("hex")}`;
  const password = randomBytes(32).toString("hex");
  signerPasswordPath = path.join(ephemeralSignerDirectory, "password");
  await writeFile(signerPasswordPath, password, { mode: 0o600 });
  await chmod(signerPasswordPath, 0o600);

  const importResult = spawnSync(
    "script",
    [
      "--quiet",
      "--command",
      `cast wallet import ${accountName} --interactive --keystore-dir ${ephemeralSignerDirectory}`,
      "/dev/null",
    ],
    {
      cwd: protocolDir,
      encoding: "utf8",
      input: `${normalizedKey}\n${password}\n${password}\n`,
      stdio: ["pipe", "ignore", "ignore"],
      timeout: 60_000,
      env: childEnvironment,
    },
  );
  const temporaryKeystorePath = path.join(ephemeralSignerDirectory, accountName);
  try {
    await stat(temporaryKeystorePath);
  } catch {
    fail("Could not create the temporary encrypted keystore from ROBINHOOD_DEPLOYER_PRIVATE_KEY.");
  }
  if (importResult.error || importResult.status !== 0) {
    fail("Foundry could not import ROBINHOOD_DEPLOYER_PRIVATE_KEY into a temporary encrypted keystore.");
  }
  signerArgs.push("--keystore", temporaryKeystorePath, "--password-file", signerPasswordPath);
} else if (process.env.ETH_KEYSTORE_ACCOUNT?.trim()) {
  signerArgs.push("--account", process.env.ETH_KEYSTORE_ACCOUNT.trim());
} else if (process.env.ETH_KEYSTORE?.trim()) {
  signerArgs.push("--keystore", process.env.ETH_KEYSTORE.trim());
} else {
  const keystoreDirectory = path.join(homedir(), ".foundry", "keystores");
  const entries = await readdir(keystoreDirectory).catch(() => []);
  const keystores = [];
  for (const entry of entries) {
    try {
      if ((await stat(path.join(keystoreDirectory, entry))).isFile()) keystores.push(entry);
    } catch {
      // Ignore non-file entries.
    }
  }
  if (keystores.length !== 1) {
    fail("Set ROBINHOOD_DEPLOYER_PRIVATE_KEY through a secure secret manager, or configure ETH_KEYSTORE_ACCOUNT/ETH_KEYSTORE.");
  }
  signerArgs.push("--account", keystores[0]);
}
if (!rawDeployerKey && signerPasswordPath) {
  signerArgs.push("--password-file", signerPasswordPath);
}
const derivedAddress = spawnSync("cast", ["wallet", "address", ...signerArgs], {
  cwd: protocolDir,
  encoding: "utf8",
  stdio: ["inherit", "pipe", "inherit"],
  env: childEnvironment,
});
if (derivedAddress.error || derivedAddress.status !== 0) {
  fail("The EVM admin address could not be derived from the configured deployer signer.");
}
const derivedAdmin = derivedAddress.stdout.match(/0x[0-9a-fA-F]{40}/)?.[0];
if (!derivedAdmin) fail("Foundry did not return a valid EVM account address.");
const configuredAdmin = process.env.NULLPOOLS_ADMIN?.trim() || derivedAdmin;
if (!/^0x[0-9a-fA-F]{40}$/.test(configuredAdmin) || configuredAdmin.toLowerCase() !== derivedAdmin.toLowerCase()) {
  fail("NULLPOOLS_ADMIN must match the account in the selected Foundry keystore.");
}
if (process.argv.includes("--check-signer")) {
  console.log(`Robinhood deployer signer is valid: ${configuredAdmin}`);
  if (ephemeralSignerDirectory) {
    await rm(ephemeralSignerDirectory, { recursive: true, force: true });
    ephemeralSignerDirectory = undefined;
  }
  process.exit(0);
}

await mkdir(path.dirname(candidatePath), { recursive: true });
await rm(candidatePath, { force: true });
const result = spawnSync(
  "forge",
  [
    "script",
    "script/DeployRobinhoodMainnet.s.sol:DeployRobinhoodMainnet",
    "--sender",
    configuredAdmin,
    "--broadcast",
    ...signerArgs,
  ],
  {
    cwd: protocolDir,
    stdio: "inherit",
    env: {
      ...childEnvironment,
      NULLPOOLS_ADMIN: configuredAdmin,
      ETH_RPC_URL: rpcUrl,
      NULLPOOLS_WRITE_DEPLOYMENT_ARTIFACT: "1",
    },
  },
);
if (result.error) fail(`Forge could not start: ${result.error.message}`);
if (result.status !== 0) {
  await rm(candidatePath, { force: true });
  fail(`Forge exited with status ${String(result.status)}. No deployment manifest was published.`);
}
if (ephemeralSignerDirectory) {
  await rm(ephemeralSignerDirectory, { recursive: true, force: true });
  ephemeralSignerDirectory = undefined;
}

let candidate;
try {
  candidate = JSON.parse(await readFile(candidatePath, "utf8"));
} catch {
  fail("Forge succeeded but did not produce its deployment candidate file.");
}
if (Number(candidate.chainId) !== 4663 || candidate.network !== "robinhood-mainnet") {
  fail("The generated candidate does not identify Robinhood Chain mainnet (4663).");
}

const contracts = [
  "registry",
  "feeDistributor",
  "router",
  "externalRouteExecutor",
  "crossChainVault",
  "hookDeployer",
  "hook",
  "factory",
];
for (const name of contracts) {
  const address = candidate[name];
  if (!/^0x[0-9a-fA-F]{40}$/.test(address ?? "")) {
    fail(`The deployment candidate has no valid ${name} address.`);
  }
  const codeCheck = spawnSync("cast", ["code", address], {
    cwd: protocolDir,
    encoding: "utf8",
      env: { ...childEnvironment, ETH_RPC_URL: rpcUrl },
  });
  if (codeCheck.error || codeCheck.status !== 0 || !codeCheck.stdout.trim() || codeCheck.stdout.trim() === "0x") {
    fail(`Post-deployment bytecode verification failed for ${name} at ${address}.`);
  }
}

const blockResult = spawnSync("cast", ["block-number"], {
  cwd: protocolDir,
  encoding: "utf8",
  env: { ...childEnvironment, ETH_RPC_URL: rpcUrl },
});
if (blockResult.error || blockResult.status !== 0 || !/^\d+$/.test(blockResult.stdout.trim())) {
  fail("The post-deployment block number could not be verified.");
}
const verifiedManifest = {
  ...candidate,
  deploymentBlock: Number(blockResult.stdout.trim()),
  deploymentManifestVersion: 1,
  deploymentStatus: "bytecode_verified",
  verifiedAt: new Date().toISOString(),
};
const temporaryPath = `${manifestPath}.tmp`;
await writeFile(temporaryPath, `${JSON.stringify(verifiedManifest, null, 2)}\n`, { mode: 0o600 });
await rename(temporaryPath, manifestPath);
await rm(candidatePath, { force: true });

console.log(`Verified deployment addresses saved to ${path.relative(repoDir, manifestPath)}.`);
const syncResult = spawnSync(
  process.execPath,
  [path.join(scriptDir, "sync-mainnet-config.mjs")],
  { cwd: repoDir, stdio: "inherit", env: childEnvironment },
);
if (syncResult.error || syncResult.status !== 0) {
  fail("The onchain deployment was verified, but application config generation failed.");
}
