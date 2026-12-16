// Used only as an in-process EVM (Cancun) for the e2e tests; no hardhat compile/test tasks.
const keys = [1, 2, 3].map((i) => `0x${i.toString(16).padStart(64, '0')}`);
module.exports = {
  solidity: '0.8.26',
  networks: {
    hardhat: {
      hardfork: 'cancun',
      blockGasLimit: 60_000_000,
      gas: 30_000_000,
      allowUnlimitedContractSize: false,
      accounts: keys.map((privateKey) => ({ privateKey, balance: (10n ** 21n).toString() })),
    },
  },
};
