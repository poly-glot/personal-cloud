#!/bin/bash
# Script to label Kubernetes nodes with roles
# Usage: ./label-nodes.sh
#
# This script assigns roles to nodes:
# - The node already labelled role=main keeps it (Traefik's volume and the NLB follow it);
#   with none labelled, the first node by name becomes main
# - Every other node: role=worker

set -e

# Ensure KUBECONFIG is set
if [ -z "$KUBECONFIG" ]; then
  echo "KUBECONFIG not set. Setting to ~/.kube/oci"
  export KUBECONFIG=~/.kube/oci
fi

echo "Using KUBECONFIG: $KUBECONFIG"
echo ""

echo "Fetching all nodes..."
NODES=$(kubectl get nodes --no-headers -o custom-columns=":metadata.name" | sort)

if [ -z "$NODES" ]; then
  echo "ERROR: No nodes found"
  exit 1
fi

echo "Found nodes:"
echo "$NODES"
echo ""

# Convert to array
NODE_ARRAY=($NODES)
NODE_COUNT=${#NODE_ARRAY[@]}

echo "Total nodes: $NODE_COUNT"
echo ""

CURRENT_MAIN=$(kubectl get nodes -l role=main --no-headers -o custom-columns=":metadata.name" | sort | head -1)
MAIN_NODE=${CURRENT_MAIN:-${NODE_ARRAY[0]}}

for NODE in "${NODE_ARRAY[@]}"; do
  ROLE=worker
  [ "$NODE" = "$MAIN_NODE" ] && ROLE=main

  echo "Labeling $NODE with role=$ROLE..."
  kubectl label nodes "$NODE" role=$ROLE --overwrite
done

# Note: MySQL no longer needs a dedicated node label
# It uses OCI Block Volumes which persist across node recreation

echo ""
echo "Node labeling complete!"
echo ""
echo "Current node labels:"
kubectl get nodes --show-labels
