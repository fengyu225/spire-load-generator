# SPIRE Load Testing Environment with KWOK & HA PostgreSQL

This repository contains a complete local environment designed to load test SPIRE. It uses **KWOK (Kubernetes WithOut Kubelet)** to simulate high-scale node volume on a minimal footprint.

## Architecture

* **Cluster**: A local [Kind](https://kind.sigs.k8s.io/) cluster configured with extra mounts for local development.
* **Fake Nodes**: [KWOK](https://kwok.sigs.k8s.io/) controller manages thousands of "fake" nodes and pods to simulate high-scale agent churn without resource overhead.
* **SPIRE Server**:
    * **DataStore**: PostgreSQL Cluster (1 Primary, 1 Read Replicas) with connection pooling and replication delay simulation.
    * **UpstreamAuthority**: HashiCorp Vault (PKI engine).
    * **Node Attestation**: `k8s_psat`.
* **Load Generator**: A custom script (`spire-load-test.sh`) that spins up ephemeral SPIRE Agents on fake KWOK nodes to stress-test the server's attestation performance.

## Repository Structure

```text
├── kind-config.yaml        # Kind cluster definition (1 CP, 4 Workers)
├── kwok/                   # KWOK Controller manifests & CRDs
│   ├── stage-fast.yaml     # Defines fast "Ready" transitions for fake nodes
│   └── ...
├── spire/                  # Main SPIRE Infrastructure
│   ├── configmaps/         # Configs for Server, Agent, and OIDC
│   ├── deployments/        # K8s Deployments/DaemonSets
│   ├── postgres/           # Docker Compose for HA Postgres Cluster
│   ├── vault/              # Docker Compose & Init scripts for Vault
│   └── ...
└── spire-load-test.sh      # Main Load Testing Script
```

## Setup Guide

### 1\. Prerequisites

Ensure you have the following installed:

* Docker & Docker Compose
* Kind (`kind`)
* Kubectl (`kubectl`)
* `jq` (for the load test script)

### 2\. Create the Cluster

Initialize the Kubernetes environment using the custom config.

```bash
kind create cluster --config kind-config.yaml --name spire-demo
```

### 3\. Start Backend Services

This setup runs the database and Vault outside of Kubernetes (via Docker Compose) but on the same Docker network (`kind`) so the SPIRE Server inside the cluster can reach them.

**Start HA PostgreSQL Cluster:**

```bash
cd spire/postgres
docker-compose up -d
# Wait ~30s for primary and replicas to sync
```

**Start Vault (Upstream Authority):**

```bash
cd ../vault
docker-compose up -d
```

### 4\. Initialize Vault

Run the initialization script to enable the PKI engine, generate the Root CA, and create the client certificates needed for SPIRE.

```bash
# Inside spire/vault directory
./init-vault.sh
```

* *Action: This script generates `vault-certs-secret.yaml`. You must apply this to the cluster:*

```bash
kubectl apply -f vault-certs-secret.yaml
```

### 5\. Install Controllers & SPIRE

First, install KWOK to handle the fake nodes.

```bash
cd ../..
kubectl apply -k kwok/
```

Next, deploy the SPIRE stack (Server, Controller Manager, Agent DaemonSet, OIDC).

```bash
kubectl apply -k spire/
```

Wait for the SPIRE Server to become ready:

```bash
kubectl -n spire get pods -l app=spire-server -w
```

## Running Load Tests

The `spire-load-test.sh` script automates the creation of fake nodes and "hollow" pods to harvest Kubernetes Service Account Tokens, which are then used by real SPIRE Agents to attest to the server.

### Usage

```bash
./spire-load-test.sh --server-address <SPIRE_SVC> --cluster-name <CLUSTER_NAME> --count <NUM_AGENTS>
```

### Example Scenario

Simulate **50 nodes** attempting to attest simultaneously:

```bash
./spire-load-test.sh \
  --server-address spire-server.spire.svc \
  --cluster-name spire-demo \
  --count 50
```

### Monitoring

* **Watch Agents**: `kubectl get pods -n spire -l app=spire-agent-load -w`
* **Check Logs**: `kubectl logs -n spire -l app=spire-agent-load --tail=20`
* **Monitor DB Connections**:
  ```bash
  cd spire/postgres
  ./monitor-connections.sh
  ```
  *This script provides a real-time view of active connections on the Primary vs. Read Replicas.*

## Cleanup

To stop a specific load test run (removes fake nodes and agents):

```bash
./spire-load-test.sh --cleanup
```

To destroy the entire environment:

```bash
kind delete cluster --name spire-demo
cd spire/postgres && docker-compose down -v
cd spire/vault && docker-compose down -v
```