#!/usr/bin/env bash
#

function exit() {
    unset DOCKER_HOST
    unset DOCKER_TLS_VERIFY
    unset DOCKER_CERT_PATH
}

trap exit EXIT

export DOCKER_HOST=tcp://127.0.0.1:2376
export DOCKER_TLS_VERIFY=1
export DOCKER_CERT_PATH="./artifacts/amd64/certs"

docker info
