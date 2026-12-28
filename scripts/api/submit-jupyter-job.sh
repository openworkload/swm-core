#!/bin/bash

# See https://github.com/jupyter/docker-stacks/blob/master/base-notebook/Dockerfile
# Client reads the script file; the server accepts only the request body
# (the old ?path= query parameter is rejected -- it read server-local files).

if [ -z "${JUPYTERHUB_API_TOKEN:-}" ]; then
  echo "Set JUPYTERHUB_API_TOKEN before submitting the Jupyter job." >&2
  exit 1
fi

JOB_SCRIPT_PATH=$(mktemp --suffix=.swm)
cat > ${JOB_SCRIPT_PATH} <<EOF
#!/bin/bash
#SWM relocatable
#SWM image jupyter/pytorch-notebook:cuda12-hub-5.2.1
#SWM ports 8888/tcp
# SWM flavor m1.small

export JUPYTERHUB_API_TOKEN=$(printf '%q' "${JUPYTERHUB_API_TOKEN}")
export JUPYTERHUB_CLIENT_ID=oauth-$USER-$(hostname)
jupyterhub-singleuser --debug
EOF

CERT=~/.swm/cert.pem
KEY=~/.swm/key.pem
CA=~/.swm/spool/secure/cluster/ca-chain-cert.pem

PORT=8443
HOST=$(hostname -s)

REQUEST=POST
HEADER="Accept: application/json"
URL="https://${HOST}:${PORT}/user/job"

curl --request ${REQUEST}\
     --cacert ${CA}\
     --cert ${CERT}\
     --key ${KEY}\
     --header "${HEADER}"\
     --data-binary "@${JOB_SCRIPT_PATH}" \
     ${URL}
echo

rm -f "${JOB_SCRIPT_PATH}"
