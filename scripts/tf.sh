#!/usr/bin/env bash
# Local wrapper around terraform. Terraform 1.5.7 predates `aws login` sessions and
# cannot read them from the profile. Those sessions also last only ~15 minutes, less
# than an EKS create, so static env credentials would expire mid-apply. Instead point
# Terraform at a throwaway profile whose credential_process asks the AWS CLI, which
# refreshes the session on demand. CI does not need this (OIDC role).
set -euo pipefail

SOURCE_PROFILE="${AWS_PROFILE:-new-profile-name}"
CONFIG="${TMPDIR:-/tmp}/exam-hello-terraform-aws-config"

cat > "$CONFIG" <<EOF
[profile terraform]
region = ${AWS_REGION:-eu-west-2}
credential_process = env -u AWS_CONFIG_FILE -u AWS_PROFILE aws configure export-credentials --profile ${SOURCE_PROFILE} --format process
EOF

export AWS_CONFIG_FILE="$CONFIG" AWS_PROFILE=terraform AWS_SDK_LOAD_CONFIG=1
exec terraform "$@"
