#!/bin/bash
set -euo pipefail  # Exit on error, undefined vars, and pipeline failures
IFS=$'\n\t'       # Stricter word splitting

# Fail closed: the default-DROP policies are only set near the end, so any
# early exit (failed DNS lookup, GitHub meta fetch, etc.) would otherwise leave
# the container with unrestricted network access. On any non-zero exit, force
# the default policies to DROP so a failure blocks traffic instead.
fail_closed() {
    local status=$?
    if [ "$status" -ne 0 ]; then
        echo "ERROR: firewall setup failed (exit $status); setting default policies to DROP (fail closed)" >&2
        iptables -P INPUT DROP || true
        iptables -P FORWARD DROP || true
        iptables -P OUTPUT DROP || true
        if ip6tables -L -n >/dev/null 2>&1; then
            ip6tables -P INPUT DROP || true
            ip6tables -P FORWARD DROP || true
            ip6tables -P OUTPUT DROP || true
        fi
    fi
    exit "$status"
}
trap fail_closed EXIT
# If a signal kills the script, bash still runs the EXIT trap but with $? = 0,
# so fail_closed would treat it as success. Exit with the conventional
# 128+signal status instead so a killed run also fails closed.
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

warn() { echo "WARNING: $*" >&2; }

# 1. Extract Docker DNS info BEFORE any flushing
DOCKER_DNS_RULES=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

# Flush existing rules and delete existing ipsets
iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true

# 2. Selectively restore ONLY internal Docker DNS resolution
if [ -n "$DOCKER_DNS_RULES" ]; then
    echo "Restoring Docker DNS rules..."
    iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
    iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
    echo "$DOCKER_DNS_RULES" | xargs -L 1 iptables -t nat
else
    echo "No Docker DNS rules to restore"
fi

# First allow DNS and localhost before any restrictions
# Allow outbound DNS
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
# Allow inbound DNS responses
iptables -A INPUT -p udp --sport 53 -j ACCEPT
# Allow outbound SSH
iptables -A OUTPUT -p tcp --dport 22 -j ACCEPT
# Allow inbound SSH responses
iptables -A INPUT -p tcp --sport 22 -m state --state ESTABLISHED -j ACCEPT
# Allow localhost
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

# Create ipset with CIDR support
ipset create allowed-domains hash:net

# Allow established connections and the allowlist set now, not after the
# policies flip. Flushing rules doesn't reset policies, so when the script is
# rerun in a running container the previous run's DROP policies are already in
# force; these rules let traffic to each allowlisted IP through as soon as it's
# added below. (On a fresh container the policies are still ACCEPT here, so
# this changes nothing; it only reorders ACCEPT rules ahead of the REJECT.)
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT

# Fetch GitHub meta information and aggregate + add their IP ranges.
# Non-fatal: since a failed run now blocks everything, a GitHub outage or API
# rate limit should only cost GitHub access, not all network access.
# On a rerun the fetch itself would be blocked, so first allow api.github.com's
# address, and pin curl to that address: its own lookup may return another one.
echo "Fetching GitHub IP ranges..."
gh_ranges=""
gh_api_ip=$(dig +noall +answer +time=3 +tries=2 A api.github.com | awk '$4 == "A" {print $5}' | head -n 1) || true
if [[ "$gh_api_ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    ipset add -exist allowed-domains "$gh_api_ip"
    gh_ranges=$(curl -s --connect-timeout 10 --max-time 30 \
        --resolve "api.github.com:443:$gh_api_ip" https://api.github.com/meta) || true
fi
if [ -n "$gh_ranges" ] && echo "$gh_ranges" | jq -e '.web and .api and .git' >/dev/null 2>&1; then
    echo "Processing GitHub IPs..."
    while read -r cidr; do
        if [[ ! "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]; then
            warn "skipping invalid CIDR range from GitHub meta: $cidr"
            continue
        fi
        echo "Adding GitHub range $cidr"
        ipset add -exist allowed-domains "$cidr"
    done < <(echo "$gh_ranges" | jq -r '(.web + .api + .git)[]' | aggregate -q)
else
    warn "could not fetch GitHub IP ranges; GitHub access will not work"
fi

# Resolve and add other allowed domains. A domain that fails to resolve (dead
# domain, DNS timeout) is skipped with a warning rather than aborting, which
# would now cut off every other domain too. Only give up if none resolve.
resolved_any=0
for domain in \
    "registry.npmjs.org" \
    "index.crates.io" \
    "static.crates.io" \
    "static.rust-lang.org" \
    "api.anthropic.com" \
    "sentry.io" \
    "statsig.com" \
    "marketplace.visualstudio.com" \
    "vscode.blob.core.windows.net" \
    "update.code.visualstudio.com"; do
    echo "Resolving $domain..."
    # `|| true`: dig exits non-zero (9) on a timeout, which set -e would
    # otherwise turn into a fatal error.
    ips=$(dig +noall +answer +time=3 +tries=2 A "$domain" | awk '$4 == "A" {print $5}') || true
    if [ -z "$ips" ]; then
        warn "failed to resolve $domain; skipping it"
        continue
    fi

    while read -r ip; do
        if [[ ! "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            warn "skipping invalid IP from DNS for $domain: $ip"
            continue
        fi
        echo "Adding $ip for $domain"
        ipset add -exist allowed-domains "$ip"
        resolved_any=1
    done < <(echo "$ips")
done

if [ "$resolved_any" -ne 1 ]; then
    echo "ERROR: no allowlisted domain resolved"
    exit 1
fi

# Get host IP from default route
HOST_IP=$(ip route | grep default | cut -d" " -f3)
if [ -z "$HOST_IP" ]; then
    echo "ERROR: Failed to detect host IP"
    exit 1
fi

HOST_NETWORK=$(echo "$HOST_IP" | sed "s/\.[0-9]*$/.0\/24/")
echo "Host network detected as: $HOST_NETWORK"

# Set up remaining iptables rules
iptables -A INPUT -s "$HOST_NETWORK" -j ACCEPT
iptables -A OUTPUT -d "$HOST_NETWORK" -j ACCEPT

# Set default policies to DROP first
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

# (The ESTABLISHED and allowlist-set ACCEPT rules were added above.)

# Explicitly REJECT all other outbound traffic for immediate feedback
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# The rules above are IPv4-only, so they'd be bypassed entirely if the
# container had IPv6. Docker usually doesn't give it IPv6, but block it anyway
# (except loopback) rather than depend on that.
if ip6tables -L -n >/dev/null 2>&1; then
    ip6tables -F
    ip6tables -X
    ip6tables -A INPUT -i lo -j ACCEPT
    ip6tables -A OUTPUT -o lo -j ACCEPT
    ip6tables -P INPUT DROP
    ip6tables -P FORWARD DROP
    ip6tables -P OUTPUT DROP
    ip6tables -A OUTPUT -j REJECT --reject-with icmp6-adm-prohibited
    echo "IPv6 traffic blocked"
else
    warn "ip6tables unavailable; IPv6 traffic is not filtered"
fi

echo "Firewall configuration complete"
echo "Verifying firewall rules..."
if curl --connect-timeout 5 https://example.com >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - was able to reach https://example.com"
    exit 1
else
    echo "Firewall verification passed - unable to reach https://example.com as expected"
fi

# Verify GitHub API access. A warning, not a failure: GitHub ranges are
# optional (see above), and the firewall is already in force at this point.
if ! curl --connect-timeout 5 https://api.github.com/zen >/dev/null 2>&1; then
    warn "unable to reach https://api.github.com; GitHub access will not work"
else
    echo "Firewall verification passed - able to reach https://api.github.com as expected"
fi
