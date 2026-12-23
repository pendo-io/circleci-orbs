set -x

# 'path' is a required parameter, save it as module_path
readonly module_path="<< parameters.path >>"
export path=$module_path

if [[ ! -d "$module_path" ]]; then
  echo "Path does not exist: \"$module_path\""
  exit 1
fi

# Select the correct terraform version - this will persist for the rest of the job
if hash tfswitch 2>/dev/null; then
  (cd "$module_path" && echo "" | tfswitch | grep -e Switched -e Reading | sed 's/^.*Switched/Switched/')
fi

# Check the terraform version is >= 0.14
tf_version=$(terraform version -json | jq -r .terraform_version)
if [ $(echo $tf_version | cut -d '.' -f 1) -lt 1 ] && [ $(echo $tf_version | cut -d '.' -f 2) -lt 14 ]; then
    echo "Your version of terraform is too old. The terraform v2 orb only supports terraform >= 0.14"
    exit 1
fi

set +x
if [ -n "$TF_REGISTRY_TOKEN" ]; then
    echo "credentials \"$TF_REGISTRY_HOST\" { token = \"$TF_REGISTRY_TOKEN\" }" >>$HOME/.terraformrc
fi
set -x

# Set TF environment variables
# These are already set in the dockerfile, but set again just in case the orb is used with a different executor
export TF_INPUT=false
export TF_PLUGIN_CACHE_DIR=/usr/local/share/terraform/plugin-cache
export TF_IN_AUTOMATION=yep

set +x
# Configure cloud credentials
GCLOUD_SERVICE_KEY="${GCLOUD_SERVICE_KEY:-$GOOGLE_SERVICE_ACCOUNT}"

readonly oidc_token_file="$HOME/oidc_token"
readonly oidc_cred_file="$HOME/gcp_cred_config.json"

# Write a new OIDC token. The rename means readers never see a partial token.
function mint_oidc_token() {
    local token
    token=$(timeout 60 circleci run oidc get 2>/dev/null) || return 1
    [[ "$token" == *.*.* ]] || return 1
    (umask 077 && echo "$token" >"$oidc_token_file.new") && mv -f "$oidc_token_file.new" "$oidc_token_file"
}

# OIDC tokens last 1 hour. gcloud and the google provider read the token file
# again when their access token expires, so keep the token in it valid.
function refresh_oidc_token() {
    local delay=1800
    trap 'kill $!; exit' TERM
    while true; do
        sleep "$delay" >/dev/null 2>&1 &
        wait $!
        if mint_oidc_token; then
            delay=1800
        else
            echo "Unable to refresh the OIDC token, retrying in 1 minute" >&2
            delay=60
        fi
    done
}

if [[ -n "$GOOGLE_PROJECT_NUMBER" && -n "$OIDC_WIP_ID" && -n "$OIDC_WIP_PROVIDER_ID" && -n "$OIDC_SERVICE_ACCOUNT_EMAIL" ]]; then
    echo "Authenticating to GCP with OIDC"

    # The token in the environment dates from the start of the job, so prefer a new one
    if ! mint_oidc_token; then
        if [[ -z "$CIRCLE_OIDC_TOKEN" ]]; then
            echo "The OIDC variables are set but no OIDC token is available" >&2
            exit 1
        fi
        echo "Unable to create a new OIDC token, using the one from the start of the job" >&2
        (umask 077 && echo "$CIRCLE_OIDC_TOKEN" >"$oidc_token_file")
    fi

    gcloud iam workload-identity-pools create-cred-config \
        "projects/$GOOGLE_PROJECT_NUMBER/locations/global/workloadIdentityPools/$OIDC_WIP_ID/providers/$OIDC_WIP_PROVIDER_ID" \
        --service-account="$OIDC_SERVICE_ACCOUNT_EMAIL" \
        --credential-source-type=text \
        --credential-source-file="$oidc_token_file" \
        --output-file="$oidc_cred_file"

    gcloud --quiet auth login --brief --cred-file="$oidc_cred_file"
    export GOOGLE_APPLICATION_CREDENTIALS="$oidc_cred_file"

    refresh_oidc_token &
    readonly oidc_refresh_pid=$!
    trap 'kill "$oidc_refresh_pid" 2>/dev/null || true' EXIT

elif [[ -n "$GCLOUD_SERVICE_KEY" ]]; then

    if [[ -n "$OIDC_WIP_ID$OIDC_WIP_PROVIDER_ID$OIDC_SERVICE_ACCOUNT_EMAIL" ]]; then
        echo "Not all of the OIDC variables are set, using the service account key" >&2
    fi

    if echo "$GCLOUD_SERVICE_KEY" | grep "{" >/dev/null; then
        echo "$GCLOUD_SERVICE_KEY" >/tmp/google_creds
    else
        echo "$GCLOUD_SERVICE_KEY" \
            | base64 --decode --ignore-garbage \
                >/tmp/google_creds
    fi

    export GOOGLE_APPLICATION_CREDENTIALS=/tmp/google_creds
    gcloud auth activate-service-account --key-file /tmp/google_creds
fi
set -x

if [[ -n "$GOOGLE_PROJECT_ID" ]]; then
    gcloud --quiet config set project "$GOOGLE_PROJECT_ID"
fi

if [[ -n "$GOOGLE_COMPUTE_ZONE" ]]; then
    gcloud --quiet config set compute/zone "$GOOGLE_COMPUTE_ZONE"
fi

# Put Aiven's provider in place if requested
if [[ -n "$AIVEN_PROVIDER" ]]; then
    ln -fs /root/aiven/* /root/.terraform.d/plugins/
fi

# Detect tfmask
TFMASK=tfmask
if ! hash $TFMASK 2>/dev/null; then
    TFMASK=cat
fi

# Detect compact_plan
COMPACT_PLAN=compact_plan
if ! hash $COMPACT_PLAN 2>/dev/null; then
    COMPACT_PLAN=cat
fi
