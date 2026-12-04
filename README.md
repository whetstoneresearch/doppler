# Doppler

[![Test](https://github.com/whetstoneresearch/doppler/actions/workflows/test.yml/badge.svg)](https://github.com/whetstoneresearch/doppler/actions/workflows/test.yml)
[![GitBook - Documentation](https://img.shields.io/badge/GitBook-Documentation-pink?logo=gitbook&logoColor=white)](https://docs.doppler.lol)
[![Foundry][foundry-badge]][foundry]
[![License: BUSL 1.1](https://img.shields.io/badge/License-BUSL%201.1-blue.svg)](https://github.com/whetstoneresearch/doppler/blob/main/LICENSE)

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg

This repository contains the [Doppler](docs/Doppler.md) Protocol along with the [Airlock](/docs/Airlock.md) contracts. You can learn more about the technical aspects in the [documentation](https://docs.doppler.lol).

## Deployments

Latest deployments can be found [here](./Deployments.md), which is a mirror of the [documentation page](https://docs.doppler.lol/resources/contract-addresses). For historical deployments, you can check the [deployments](./deployments/) folder, which contains the deployment logs for each network.

## Usage

### Installation

First, you will need to install [Foundry](https://book.getfoundry.sh/getting-started/installation) if you don't already have it. Then, run the following commands:

```shell
# Clone the repository
$ git clone git@github.com:whetstoneresearch/doppler.git

# Install the dependencies
$ make install
```

### Testing

Tests are separated into 3 different folders:

- `unit`: unit and fuzz tests for individual contracts and libraries, deployed using a minimal local setup (for example only the contract being tested, dependencies are usually mocked)
- `inveriant`: invariant tests for specific contracts or flows, deployed using a more complete local setup (including real dependencies)
- `integration`: specific end-to-end tests including our different modules and their dependencies with the goal of validating the `create` and `migrate` flows

```shell
# Copy the example a .env file and fill the RPC endpoints
$ cp .env.example .env

# Then run the tests
$ make test

# You can also only run the invariant tests
$ make fuzz

# And even run longer fuzz tests
$ make deep-fuzz
```

Tests can be tweaked from the `.env` file, this is a nice way to try different testing scenarios without recompiling the contracts:

```shell
IS_TOKEN_0=FALSE
USING_ETH=FALSE
FEE=30
```

### Deploying

See the deployment documentation in [docs/Deployment.md](/docs/Deployment.md). Configure the required environment variables in `.env` or GitHub, then use the **Deploy Contracts** GitHub Action. Local `forge script` commands are also documented for simulation and manual execution.

Deployment tooling supports Ethereum, BNB Smart Chain (BSC), Monad, Robinhood Chain, Arc, Base, Arbitrum One, and Base Sepolia. Chain-specific wrappers and required RPC environment variables are listed in the deployment documentation.
