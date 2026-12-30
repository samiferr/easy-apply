#!/usr/bin/env bash
# Stops GitHub Actions from redeploying Easy Apply. Run on your own computer
# (needs the GitHub CLI, logged in with `gh auth login`), before uninstall.sh.
#
#   bash disable-pipeline.sh                   # disable the deploy workflow
#   bash disable-pipeline.sh --delete-secrets  # ...and delete its secrets/variables
set -euo pipefail

REPO="samiferr/easy-apply"

DELETE_SECRETS=false
case "${1:-}" in
    "") ;;
    --delete-secrets) DELETE_SECRETS=true ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
esac

gh workflow disable deploy.yml --repo "$REPO"
echo "Deploy workflow disabled."

running="$(gh run list --repo "$REPO" --workflow deploy.yml --limit 20 \
    --json status,url --jq '.[] | select(.status != "completed") | .url')"
if [ -n "$running" ]; then
    echo "A deploy is still queued or running. Cancel it or let it finish first:"
    echo "$running"
    exit 1
fi

if $DELETE_SECRETS; then
    read -r -p "Delete the deploy secrets and variables of $REPO? [y/N] " answer
    [ "$answer" = "y" ] || exit 0
    for name in \
        VPS_HOST VPS_USER VPS_SSH_KEY VPS_SSH_PORT DOMAIN INCLUDE_WWW \
        DATABASE_URL DJANGO_SECRET_KEY LETSENCRYPT_EMAIL TIME_ZONE \
        DEEPSEEK_API_KEY DEEPSEEK_API_BASE DEEPSEEK_MODEL DEEPSEEK_TIMEOUT \
        EMAIL_BACKEND EMAIL_HOST EMAIL_PORT EMAIL_HOST_USER EMAIL_HOST_PASSWORD \
        EMAIL_USE_TLS DEFAULT_FROM_EMAIL RESEND_API_KEY \
        GOOGLE_OAUTH_CLIENT_ID GOOGLE_OAUTH_CLIENT_SECRET \
        LEGAL_NAME LEGAL_ADDRESS LEGAL_EMAIL LEGAL_JURISDICTION LEGAL_REGISTRATION \
        LEGAL_DIRECTOR LEGAL_HOST_NAME LEGAL_HOST_ADDRESS LEGAL_DPO_EMAIL
    do
        if gh secret delete "$name" --repo "$REPO" 2>/dev/null; then
            echo "  deleted secret $name"
        fi
        if gh variable delete "$name" --repo "$REPO" 2>/dev/null; then
            echo "  deleted variable $name"
        fi
    done
fi
