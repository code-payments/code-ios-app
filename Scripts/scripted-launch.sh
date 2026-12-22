#!/usr/bin/env bash
# Requires a booted disposable Loupe simulator with the Debug app installed.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ! $1 =~ ^sim:[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$ ]]; then
    echo "Usage: $0 sim:<udid> [scenario-id]" >&2
    exit 2
fi
target=$1
scenario=scripted-base
if [[ $# == 2 ]]; then scenario=$2; fi
if [[ ! $scenario =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    echo "Expected a scenario id without a mode suffix" >&2
    exit 2
fi

app=com.flipcash.app.ios
if [[ $scenario == request-pay ]]; then
    loupe launch "$target" "$app" -with none -args --ui-testing -args --e2e-scenario -args "$scenario" -args --manual-payment-dwell
else
    loupe launch "$target" "$app" -with none -args --ui-testing -args --e2e-scenario -args "$scenario:record"
fi

# Wait for the launched process to accept the link before sending it.
wait_for_text() {
    loupe sequence "$target" "[{\"action\":\"wait\",\"match\":{\"text\":\"$1\",\"waitMs\":$2}}]" -noScreen >/dev/null
}

if ! wait_for_text "Log In" 3000 2>/dev/null; then
    if wait_for_text Allow 1000 2>/dev/null; then
        echo "Answer the notification alert to continue to Log In."
    fi
    wait_for_text "Log In" 20000
fi
loupe open "$target" flipcash://e2e-scripted-login
if wait_for_text Open 2000 2>/dev/null; then
    echo "Tap Open to confirm the Flipcash login link."
elif wait_for_text Allow 1000 2>/dev/null; then
    echo "Answer the notification alert to continue."
elif wait_for_text OK 3000 2>/dev/null; then
    echo "Notification prompt. Tap OK and answer the system alert to continue."
else
    wait_for_text Money 20000
    echo "Main screen reached."
fi
loupe app-pid "$target" "$app"
