#!/usr/bin/env bash
# Ordered teardown. The ALB and its target groups are created by the load balancer
# controller, not Terraform, so they must go first or the VPC cannot be deleted.
set -euo pipefail

ENV="${1:-dev}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLUSTER="exam-hello-${ENV}"

read -r -p "Destroy environment '${ENV}' (cluster ${CLUSTER})? Type the environment name: " answer
[ "$answer" = "$ENV" ] || { echo "aborted"; exit 1; }

if aws eks update-kubeconfig --name "$CLUSTER" --alias "$CLUSTER" >/dev/null 2>&1; then
  # Stop Argo CD from recreating what we delete.
  kubectl -n argocd scale statefulset argocd-application-controller --replicas=0 || true
  # The controller removes the ALB when the last Ingress in the group is gone.
  kubectl delete ingress --all --all-namespaces --wait=true --timeout=5m || true
  echo "waiting for the ALB to disappear..."
  for _ in $(seq 1 30); do
    left=$(aws elbv2 describe-load-balancers \
      --query "length(LoadBalancers[?starts_with(LoadBalancerName, 'k8s-examhello')])" --output text)
    [ "$left" = "0" ] && break
    sleep 10
  done
fi

"$ROOT/scripts/tf.sh" -chdir="$ROOT/terraform/env" init -input=false -reconfigure -backend-config="envs/${ENV}.s3.tfbackend"
"$ROOT/scripts/tf.sh" -chdir="$ROOT/terraform/env" destroy -input=false -var-file="envs/${ENV}.tfvars"

echo
echo "Environment '${ENV}' is gone. Account-level leftovers remain:"
echo "  roles and ECR:  ./scripts/tf.sh -chdir=terraform/account destroy"
echo "  state bucket and lock table (created by scripts/bootstrap-state.sh): delete by hand last"
