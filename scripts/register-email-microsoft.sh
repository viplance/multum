#!/bin/sh
# Uses the signed-in Azure CLI account. Creates only a public native app;
# no subscription, billing resource, app secret, or tenant-wide admin grant.
set -eu
cd "$(dirname "$0")/.."
if ! command -v az >/dev/null 2>&1; then
    echo 'Azure CLI is required. Install it and run: az login --allow-no-subscriptions' >&2
    exit 1
fi
existing=$(az ad app list --display-name 'Multum Chat' --query "[?displayName=='Multum Chat'].appId" --output tsv)
if [ -n "$existing" ]; then
    echo 'A Multum Chat registration already exists. Review it before creating another:' >&2
    az ad app list --display-name 'Multum Chat' --query "[].{appId:appId,id:id,displayName:displayName}" --output json
    exit 0
fi
az ad app create \
    --display-name 'Multum Chat' \
    --sign-in-audience AzureADandPersonalMicrosoftAccount \
    --public-client-redirect-uris 'multum-mail://oauth2redirect' \
    --is-fallback-public-client true \
    --required-resource-accesses @scripts/email-microsoft-permissions.json \
    --query '{appId:appId,id:id}' --output json
