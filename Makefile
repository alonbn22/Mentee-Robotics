# Day-0 bootstrap and day-2 helpers. Everything after bootstrap is driven by Git.
ENV         ?= dev
CLUSTER     := exam-hello-$(ENV)
REPO        := alonbn22/Mentee-Robotics
ARGOCD_VER  := 10.20.6
export AWS_PROFILE ?= new-profile-name
export AWS_REGION  ?= eu-west-2

# Local terraform goes through a wrapper that exports the `aws login` session as env credentials.
TF     := ./scripts/tf.sh
TF_ENV := $(TF) -chdir=terraform/env
# e.g. `make infra TF_FLAGS=-auto-approve` to skip the interactive "yes"
TF_FLAGS ?=

.PHONY: state account infra kubeconfig argocd outputs ci-vars live urls passwords destroy

state: ## Remote state bucket + lock table (once per account)
	./scripts/bootstrap-state.sh

account: ## IAM roles + ECR. Human-applied: no role may call IAM under the exam boundary
	$(TF) -chdir=terraform/account init -input=false
	$(TF) -chdir=terraform/account apply -input=false $(TF_FLAGS)

infra: ## VPC, EKS and friends for $(ENV). Normally run by the terraform pipeline
	$(TF_ENV) init -input=false -reconfigure -backend-config=envs/$(ENV).s3.tfbackend
	$(TF_ENV) apply -input=false -var-file=envs/$(ENV).tfvars $(TF_FLAGS)

kubeconfig:
	aws eks update-kubeconfig --name $(CLUSTER) --alias $(CLUSTER)

outputs: ## Publish non-secret Terraform outputs to Git for Argo CD
	./scripts/publish-outputs.sh $(ENV)

argocd: kubeconfig ## One-time: install Argo CD and hand the cluster to Git
	helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
	  --version $(ARGOCD_VER) --namespace argocd --create-namespace \
	  -f gitops/argocd/values.yaml --wait --timeout 10m
	kubectl apply -f gitops/root-app.yaml

ci-vars: ## Tell GitHub Actions where AWS is (variables, not secrets: nothing here is sensitive)
	gh variable set AWS_REGION     -R $(REPO) -b "$(AWS_REGION)"
	gh variable set ECR_REPOSITORY -R $(REPO) -b "exam-hello-world"
	gh variable set AWS_ROLE_ARN   -R $(REPO) -b "$$($(TF) -chdir=terraform/account output -raw github_ecr_role_arn)"
	gh variable set TF_ROLE_ARN    -R $(REPO) -b "$$($(TF) -chdir=terraform/account output -raw github_terraform_role_arn)"
	@alb=$$(kubectl -n hello-world get ingress hello-world -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null); \
	  if [ -n "$$alb" ]; then gh variable set APP_URL -R $(REPO) -b "https://$$alb"; else echo "ALB not ready yet: rerun to set APP_URL"; fi

urls: ## Where everything is
	@alb=$$(kubectl -n hello-world get ingress hello-world -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'); \
	  echo "app:      https://$$alb"; echo "argo cd:  https://$$alb:8443"; echo "grafana:  https://$$alb:9443"

live: ## Which version is live: what users get, what Kubernetes runs, what Git says
	@alb=$$(kubectl -n hello-world get ingress hello-world -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'); \
	  echo "serving:  $$(curl -fsSk https://$$alb/version)"
	@echo "running:  $$(kubectl -n hello-world get deploy hello-world -o jsonpath='{.spec.template.spec.containers[0].image}')"
	@echo "in git:   $$(yq '.images[0].newTag' gitops/apps/hello-world/kustomization.yaml)"
	@kubectl -n argocd get application hello-world -o jsonpath='argo cd:  {.status.sync.status} / {.status.health.status}{"\n"}'

passwords: ## Admin logins (Argo CD: user admin, Grafana: user admin)
	@echo "argo cd:  $$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
	@echo "grafana:  $$(aws secretsmanager get-secret-value --secret-id exam/hello-$(ENV)/grafana-admin --query SecretString --output text | jq -r '."admin-password"')"

destroy: ## Ordered teardown; see scripts/destroy.sh
	./scripts/destroy.sh $(ENV)
