#!/bin/bash
set -e


NAMESPACE="spire"
SPIRE_SERVER_PORT="8081"
TRUST_DOMAIN="example.org"
AGENT_IMAGE="ghcr.io/spiffe/spire-agent:1.11.2"
TOKEN_DIR="./load-test-tokens-temp"

usage() {
    echo "Usage: $0 --server-address <addr> --cluster-name <name> --count <num> [options]"
    echo ""
    echo "Required Arguments:"
    echo "  -s, --server-address  Address of the SPIRE Server (e.g., spire-server.spire.svc)"
    echo "  -c, --cluster-name    Cluster name for k8s_psat attestation"
    echo "  -n, --count           Number of agents to simulate"
    echo ""
    echo "Optional Arguments:"
    echo "  -p, --port            SPIRE Server Port (default: 8081)"
    echo "  -t, --trust-domain    Trust Domain (default: example.org)"
    echo "  --cleanup             Run cleanup routine only"
    echo "  --help                Show this help message"
    echo ""
    echo "Example:"
    echo "  $0 --server-address spire-server.spire.svc --cluster-name production-eks --count 30"
    exit 1
}

log() {
    echo "[$(date +'%Y-%m-%dT%H:%M:%S')] $1"
}

check_prereqs() {
    if ! command -v kubectl &> /dev/null; then
        log "Error: kubectl is not installed."
        exit 1
    fi
    
    if ! kubectl get configmap spire-bundle -n "$NAMESPACE" &> /dev/null; then
        log "Error: ConfigMap 'spire-bundle' not found in namespace '$NAMESPACE'. Agents will fail to start."
        exit 1
    fi
}

cleanup() {
    log "Starting cleanup..."
    
    log "Deleting StatefulSet..."
    kubectl delete statefulset spire-agent-load -n "$NAMESPACE" --ignore-not-found

    log "Deleting Hollow Pods..."
    kubectl delete pods -n "$NAMESPACE" -l app=spire-agent-hollow --ignore-not-found

    log "Deleting KWOK Nodes..."
    kubectl delete nodes -l type=kwok --ignore-not-found

    log "Deleting Secrets and ConfigMaps..."
    kubectl delete secret load-test-tokens -n "$NAMESPACE" --ignore-not-found
    kubectl delete configmap spire-agent-load-config -n "$NAMESPACE" --ignore-not-found

    log "Removing local token directory..."
    rm -rf "$TOKEN_DIR"

    log "Cleanup complete."
}

CLEANUP_ONLY=false

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -s|--server-address) SPIRE_SERVER_ADDRESS="$2"; shift ;;
        -p|--port) SPIRE_SERVER_PORT="$2"; shift ;;
        -n|--count) AGENT_COUNT="$2"; shift ;;
        -c|--cluster-name) CLUSTER_NAME="$2"; shift ;;
        -t|--trust-domain) TRUST_DOMAIN="$2"; shift ;;
        --cleanup) CLEANUP_ONLY=true ;;
        --help) usage ;;
        *) echo "Unknown parameter passed: $1"; usage ;;
    esac
    shift
done

if [ "$CLEANUP_ONLY" = true ]; then
    cleanup
    exit 0
fi

if [[ -z "$SPIRE_SERVER_ADDRESS" || -z "$AGENT_COUNT" || -z "$CLUSTER_NAME" ]]; then
    echo "Error: Missing required arguments."
    usage
fi

check_prereqs

log "Starting SPIRE Load Test Setup"
log "Configuration: $AGENT_COUNT agents, Server: $SPIRE_SERVER_ADDRESS:$SPIRE_SERVER_PORT, Cluster: $CLUSTER_NAME"

# 1. Create KWOK Nodes
log "Creating $AGENT_COUNT fake KWOK nodes..."
NODE_YAML=""
for i in $(seq 0 $(($AGENT_COUNT - 1))); do
    NODE_YAML+="
apiVersion: v1
kind: Node
metadata:
  name: load-test-node-$i
  annotations:
    kwok.x-k8s.io/node: \"fake\"
  labels:
    type: kwok
    kubernetes.io/os: linux
spec:
  taints:
  - key: kwok.x-k8s.io/node
    value: fake
    effect: NoSchedule
---"
done
echo "$NODE_YAML" | kubectl apply -f - > /dev/null

log "Waiting 5 seconds for nodes to register..."
sleep 5

# 2. Create Hollow Pods
log "Creating $AGENT_COUNT hollow pods..."
POD_YAML=""
for i in $(seq 0 $(($AGENT_COUNT - 1))); do
    POD_YAML+="
apiVersion: v1
kind: Pod
metadata:
  name: spire-agent-hollow-$i
  namespace: $NAMESPACE
  labels:
    app: spire-agent-hollow
spec:
  serviceAccountName: spire-agent
  nodeName: load-test-node-$i
  tolerations:
  - key: kwok.x-k8s.io/node
    operator: Exists
    effect: NoSchedule
  containers:
  - name: pause
    image: registry.k8s.io/pause:3.9
---"
done
echo "$POD_YAML" | kubectl apply -f - > /dev/null

log "Waiting 10 seconds for API server to acknowledge pods..."
sleep 10

# 3. Harvest Tokens
log "Harvesting tokens to $TOKEN_DIR..."
mkdir -p "$TOKEN_DIR"

for i in $(seq 0 $(($AGENT_COUNT - 1))); do
    # Only log every 10th token to reduce noise if count is high
    if (( $i % 10 == 0 )); then log "Generating token for agent $i..."; fi
    
    kubectl create token spire-agent \
        -n "$NAMESPACE" \
        --bound-object-kind Pod \
        --bound-object-name spire-agent-hollow-$i \
        --audience spire-server \
        --duration 720h \
        > "$TOKEN_DIR/agent-$i.token"
done

# 4. Create Kubernetes Secret
log "Creating Secret 'load-test-tokens'..."
kubectl delete secret load-test-tokens -n "$NAMESPACE" --ignore-not-found > /dev/null

# Build the secret command dynamically to handle variable counts
SECRET_CMD="kubectl create secret generic load-test-tokens -n $NAMESPACE"
for i in $(seq 0 $(($AGENT_COUNT - 1))); do
    SECRET_CMD="$SECRET_CMD --from-file=agent-$i.token=$TOKEN_DIR/agent-$i.token"
done

eval "$SECRET_CMD" > /dev/null
log "Secret created successfully."

# 5. Create Agent ConfigMap
log "Creating ConfigMap 'spire-agent-load-config'..."
cat <<EOF | kubectl apply -f - > /dev/null
apiVersion: v1
kind: ConfigMap
metadata:
  name: spire-agent-load-config
  namespace: $NAMESPACE
data:
  agent.conf: |
    agent {
        data_dir = "/run/spire/data"
        log_level = "DEBUG"
        server_address = "$SPIRE_SERVER_ADDRESS"
        server_port = "$SPIRE_SERVER_PORT"
        trust_bundle_path = "/run/spire/bundle/bundle.crt"
        trust_domain = "$TRUST_DOMAIN"
    }

    plugins {
        NodeAttestor "k8s_psat" {
            plugin_data {
                cluster = "$CLUSTER_NAME"
                token_path = "/run/spire/token/token"
            }
        }
        KeyManager "memory" {
            plugin_data {}
        }
        WorkloadAttestor "unix" {
            plugin_data {}
        }
    }
EOF

# 6. Deploy StatefulSet
log "Deploying StatefulSet 'spire-agent-load'..."
cat <<EOF | kubectl apply -f -
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: spire-agent-load
  namespace: $NAMESPACE
spec:
  replicas: $AGENT_COUNT
  serviceName: spire-agent-load
  podManagementPolicy: Parallel
  selector:
    matchLabels:
      app: spire-agent-load
  template:
    metadata:
      labels:
        app: spire-agent-load
    spec:
      serviceAccountName: spire-agent
      initContainers:
      - name: copy-token
        image: busybox:1.36
        command:
        - /bin/sh
        - -c
        - |
          ORDINAL=\${HOSTNAME##*-}
          echo "I am pod \$HOSTNAME, ordinal=\$ORDINAL"
          echo "Copying agent-\${ORDINAL}.token to /run/spire/token/token"
          if [ -f "/tokens/agent-\${ORDINAL}.token" ]; then
             cp /tokens/agent-\${ORDINAL}.token /run/spire/token/token
             chmod 600 /run/spire/token/token
             echo "Done"
          else
             echo "Error: Token file /tokens/agent-\${ORDINAL}.token not found!"
             ls -la /tokens
             exit 1
          fi
        volumeMounts:
        - name: tokens
          mountPath: /tokens
          readOnly: true
        - name: token-dir
          mountPath: /run/spire/token
      containers:
      - name: spire-agent
        image: $AGENT_IMAGE
        args: ["-config", "/run/spire/config/agent.conf"]
        ports:
        - containerPort: 8080
          name: health
        readinessProbe:
          httpGet:
            path: /ready
            port: health
          initialDelaySeconds: 5
          periodSeconds: 5
        volumeMounts:
        - name: config
          mountPath: /run/spire/config/agent.conf
          subPath: agent.conf
        - name: bootstrap
          mountPath: /run/spire/bundle
          readOnly: true
        - name: token-dir
          mountPath: /run/spire/token
          readOnly: true
        - name: data
          mountPath: /run/spire/data
      volumes:
      - name: config
        configMap:
          name: spire-agent-load-config
      - name: bootstrap
        configMap:
          name: spire-bundle
      - name: tokens
        secret:
          secretName: load-test-tokens
      - name: token-dir
        emptyDir: {}
      - name: data
        emptyDir: {}
EOF

log "============================================================"
log "Load test deployment initiated!"
log "Use the following command to watch the agents:"
log "kubectl get pods -n $NAMESPACE -l app=spire-agent-load -w"
log ""
log "To check logs for attestation:"
log "kubectl logs -n $NAMESPACE spire-agent-load-0 -c spire-agent | grep 'Node attestation'"
log ""
log "When finished, run this script with --cleanup"
log "============================================================"