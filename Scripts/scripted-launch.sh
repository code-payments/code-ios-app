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

# Wait for the launched process to accept the link before sending it.
wait_for_text() {
    loupe sequence "$target" "[{\"action\":\"wait\",\"match\":{\"text\":\"$1\",\"waitMs\":$2}}]" -noScreen >/dev/null
}

wait_with_prompts() {
    local screen=$1 deadline=$((SECONDS + 30)) prompt
    shift
    until wait_for_text "$screen" 1000 2>/dev/null; do
        if (( SECONDS >= deadline )); then
            echo "Timed out waiting for $screen" >&2
            return 1
        fi
        for prompt in "$@"; do
            if wait_for_text "$prompt" 250 2>/dev/null; then
                loupe tap "$target" -text "$prompt"
                break
            fi
        done
    done
}

if [[ $scenario == request-pay ]]; then
    pid=$(loupe launch "$target" "$app" -with none -args --ui-testing -args --e2e-scenario -args "$scenario" -args --manual-payment-dwell | plutil -extract pid raw -)
    wait_with_prompts "Log In" Allow
    if [[ $(loupe app-pid "$target" "$app" | plutil -extract pid raw -) != "$pid" ]]; then
        echo "The scripted Flipcash process exited before login." >&2
        exit 1
    fi
    loupe open "$target" flipcash://e2e-scripted-login
    wait_with_prompts Money Open OK Allow
    loupe sequence "$target" - -noScreen <<'STEPS'
    [
        {"action":"tap","match":{"text":"Money"}},
        {"action":"wait","match":{"id":"balance-header","text":"$25.00","waitMs":20000}},
        {"action":"tap","match":{"text":"Groups"}},
        {"action":"tap","match":{"id":"chat-row-group","text":"Scripted Group","contains":true,"waitMs":20000}},
        {"action":"tap","match":{"text":"$10.00 each, From Sam","contains":true,"waitMs":20000}},
        {"action":"wait","match":{"id":"payment-request-pay-button","text":"Pay $10.00","waitMs":20000}}
    ]
STEPS
    echo "Sam's request is open. Tap Pay \$10.00 and swipe to pay."
    exit 0
fi

loupe launch "$target" "$app" -with none -args --ui-testing -args --e2e-scenario -args "$scenario:record"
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
