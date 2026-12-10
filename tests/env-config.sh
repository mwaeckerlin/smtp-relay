#!/usr/bin/env bash
# Environment contract: every operator setting reaches the effective
# postfix configuration — the image default when the variable is unset,
# the operator's value when it is set.
#
# Each case starts the image with its environment, waits until init has
# configured postfix and the master listens (the --healthcheck probe
# answers), and reads the effective value with `postconf -h` inside the
# running container. `--network none` keeps the container off every
# network; `--pull=never` tests the local build.
#
# Usage: tests/env-config.sh IMAGE

set -uo pipefail

IMAGE="${1:-mwaeckerlin/smtp-relay}"

PASS=0
FAIL=0
declare -a FAILED_NAMES
declare -a CONTAINERS

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

# Only a container that this invocation created is carried on, by its id: a
# docker command that creates a container prints its 64-hex id as the last
# line, anything else is a failure and removes nothing.
_created_id() {
    local last="${1##*$'\n'}"
    [[ "${last}" =~ ^[0-9a-f]{64}$ ]] && CID="${last}" || CID=""
    [[ -n "${CID}" ]]
}

# a container that cannot be removed fails the run: it would stay behind
_cleanup() {
    local status=$? output
    trap - EXIT
    if [[ ${#CONTAINERS[@]} -gt 0 ]] && ! output=$(docker rm -f "${CONTAINERS[@]}" 2>&1); then
        echo "FAIL  the containers ${CONTAINERS[*]} could not be removed: ${output}" >&2
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
trap _cleanup EXIT

_image_exists() {
    if docker image inspect "${IMAGE}" > /dev/null 2>&1; then
        return 0
    fi
    _fail "image_exists" "image not built — run 'npm run build' first"
    return 1
}

# Start the image with the given docker arguments; sets CID once init is
# done and the SMTP listener answers, fails after 60 probes.
_start() {
    local name="$1" i
    shift
    local output
    if ! output=$(docker run -d --pull=never --network none "$@" "${IMAGE}" 2>&1) || ! _created_id "${output}"; then
        CID=""
        _fail "${name}_started" "the container could not be started: ${output}"
        return 1
    fi
    CONTAINERS+=("${CID}")
    for i in $(seq 1 60); do
        if docker exec "${CID}" /usr/bin/init --healthcheck > /dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    _fail "${name}_started" "listener never came up: $(docker logs "${CID}" 2>&1)"
    return 1
}

_expect() {
    local name="$1" param="$2" want="$3" got
    got=$(docker exec "${CID}" /usr/sbin/postconf -h "${param}" 2>/dev/null)
    if [[ "${got}" == "${want}" ]]; then
        _pass "${name}"
    else
        _fail "${name}" "${param} = '${got}', expected '${want}'"
    fi
}

echo "==> Environment contract: settings reach the effective configuration"

_image_exists || { echo ""; echo "==> Environment contract results: 0 passed, 1 failed"; exit 1; }

if _start defaults; then
    _expect default_mynetworks mynetworks "127.0.0.1/32 192.168.0.0/16 172.16.0.0/12 10.0.0.0/8"
    _expect default_relayhost  relayhost  ""
fi

if _start override \
       -e MYNETWORKS="10.1.0.0/16, 127.0.0.0/8" \
       -e RELAYHOST=relay.example.com:587; then
    _expect override_mynetworks mynetworks "10.1.0.0/16, 127.0.0.0/8"
    _expect override_relayhost  relayhost  "[relay.example.com]:587"
fi

if _start relayhost_without_port -e RELAYHOST=relay.example.com; then
    _expect relayhost_without_port relayhost "[relay.example.com]"
fi

# The name postfix announces to every receiving server. Without one it
# takes the container hostname, which docker fills with the container
# id; that name resolves nowhere, receivers refuse the mail and
# blocklists record the sending address.
_expect_log() {
    local name="$1" want="$2" got
    got=$(docker logs "${CID}" 2>&1)
    if [[ "${got}" == *"${want}"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "the log has no '${want}': ${got}"
    fi
}

_expect_not_in_log() {
    local name="$1" unwanted="$2" got
    got=$(docker logs "${CID}" 2>&1)
    if [[ "${got}" == *"${unwanted}"* ]]; then
        _fail "${name}" "the log carries '${unwanted}'"
    else
        _pass "${name}"
    fi
}

if _start mailhost -e MAILHOST=mail.example.com; then
    _expect mailhost_myhostname myhostname "mail.example.com"
    _expect_not_in_log mailhost_no_warning "WARNING! myhostname"
fi

# `hostname:` in the compose file is the other correct way, and it must
# not produce a warning either.
if _start container_hostname --hostname mail.example.com; then
    _expect container_hostname_myhostname myhostname "mail.example.com"
    _expect_not_in_log container_hostname_no_warning "WARNING! myhostname"
fi

# Neither set: docker's own default, and the start says what it costs.
if _start unnamed; then
    _expect_log unnamed_warns "WARNING! myhostname"
    _expect_log unnamed_names_the_cost "blocklists record the sending address"
fi

echo ""
echo "==> Environment contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed checks: ${FAILED_NAMES[*]}"
    exit 1
fi
