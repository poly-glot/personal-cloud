# Redis Database

Single-master Redis with persistence (AOF + RDB) on OCI Kubernetes. 1Gi memory limit.

Data lives in the `redis` folder of the shared volume (claim `shared-data`, applied from [`shared-storage/`](../shared-storage)). To add a replica, copy the master Deployment with `subPath: redis-replica` on the same claim and add a `replica.conf` block to `redis-config.yaml`.

## Prerequisites

- `kubectl` configured with OCI kubeconfig
- Traefik ingress controller with Let's Encrypt
- The `shared-data` claim: create the `redis` namespace, then `kubectl apply -k shared-storage/`
- DNS record for `redis.junaid.guru` pointing to your cluster

```bash
export KUBECONFIG=~/.kube/oci
```

## 1. Update Secrets

Replace placeholders before deploying:

**redis-secret.yaml** — set `<<redis-password-here>>` (2 occurrences)

**redis-config.yaml** — set `<<redis-password-here>>` in `requirepass` and `masterauth` (2 occurrences)

**redis-commander.yaml** — set `<<username-here>>` and `<<password-here>>` for basic auth

## 2. Deploy

```bash
kubectl apply -k redis-database/
```

## 3. Verify

```bash
# Watch pods come up
kubectl get pods -n redis -w

# Confirm master is responsive
kubectl exec -n redis deploy/redis-master -- redis-cli -a <your-password> ping
```

## 4. Connect via CLI

```bash
kubectl apply -f redis-database/redis-cli-pod.yaml
kubectl exec -it -n redis redis-cli -- sh
redis-cli -h redis-master -a $REDIS_PASSWORD
```

Delete the CLI pod when done:

```bash
kubectl delete -f redis-database/redis-cli-pod.yaml
```

## 5. Redis Commander UI

Accessible at `https://redis.junaid.guru` (protected by basic auth).

## Services

| Service | DNS | Use |
|---------|-----|-----|
| `redis-master` | `redis-master.redis.svc.cluster.local:6379` | Read/Write |
| `redis-service` | `redis-service.redis.svc.cluster.local:6379` | Any pod with `app=redis` selector |

## Connecting from Other Namespaces

Applications in other namespaces can use the secret values:

```yaml
env:
  - name: REDIS_URL
    valueFrom:
      secretKeyRef:
        name: redis-secret
        key: REDIS_URL
```

Or connect directly using the cross-namespace DNS:

```
redis-master.redis.svc.cluster.local:6379
```

## Uninstall

```bash
kubectl delete -k redis-database/
```

This deletes the `redis` namespace, and the `shared-data` claim with it. The volume is `Retain`, so the data stays in its `redis` folder. To bind the claim again, clear the old UID with `kubectl patch pv shared-data-redis --type json -p '[{"op":"remove","path":"/spec/claimRef/uid"}]'`, recreate the namespace and apply `shared-storage/`.
