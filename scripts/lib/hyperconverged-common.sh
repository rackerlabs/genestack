#!/usr/bin/env bash
# shellcheck disable=SC2124,SC2145,SC2294,SC2086,SC2087,SC2155
#
# Hyperconverged Lab Common Library
#
# This library contains shared functions and configurations used by both
# Kubespray and Talos Linux hyperconverged lab deployments.
#
# Source this file from platform-specific scripts:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/hyperconverged-common.sh"
#

#############################################################################
# Common Variables and Defaults
#############################################################################

export TEST_LEVEL="${TEST_LEVEL:-off}"
export LAB_NETWORK_MTU="${LAB_NETWORK_MTU:-1500}"
# enable or disable the deployment of openstack services within the lab environment.
export DISABLE_OPENSTACK=${DISABLE_OPENSTACK:-false}
export HYPERCONVERGED_ENVOY_GATEWAY_CONFIG="${HYPERCONVERGED_ENVOY_GATEWAY_CONFIG:-false}"
export HYPERCONVERGED_ENVOY_GATEWAY_ACME="${HYPERCONVERGED_ENVOY_GATEWAY_ACME:-false}"

#############################################################################
# Common Utility Functions
#############################################################################

# Source common functions (installYq, ensureYq)
# Note: hyperconverged scripts run from a workstation, so we use a relative path
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/functions.sh"

function _ssh() {
    ssh ${SSH_OPTS_STR} -t "${SSH_TARGET}" "$@"
}

function parseCommonArgs() {
    # Parse common command line arguments
    # Usage: parseCommonArgs "$@"
    # Sets: RUN_EXTRAS, INCLUDE_LIST, EXCLUDE_LIST

    RUN_EXTRAS=0

    if [ "${HYPERCONVERGED_CINDER_VOLUME:-false}" = "true" ]; then
        # barbican is needed for iSCSI encrypted volumes and cinder install has to be
        #  done much later during the cinder volume setup; trove is also included since
        #  cinder volume support was added to support trove development
        INCLUDE_LIST=("keystone" "barbican" "glance" "nova" "neutron" "placement" "trove")
        EXCLUDE_LIST=("cinder")
    else
        INCLUDE_LIST=("keystone" "glance" "cinder" "nova" "neutron" "placement")
        EXCLUDE_LIST=()
    fi

    while [ $# -gt 0 ]; do
        case "$1" in
            -x)
                RUN_EXTRAS=1
                shift
                ;;
            -i)
                if [ -z "${2:-}" ]; then
                    echo "Option -i requires a comma-separated service list" >&2
                    exit 1
                fi
                old_IFS="$IFS"
                IFS=','
                read -r -a INCLUDE_LIST <<< "$2"
                IFS="$old_IFS"
                shift 2
                ;;
            -e)
                if [ -z "${2:-}" ]; then
                    echo "Option -e requires a comma-separated service list" >&2
                    exit 1
                fi
                old_IFS="$IFS"
                IFS=','
                read -r -a EXCLUDE_LIST <<< "$2"
                IFS="$old_IFS"
                shift 2
                ;;
            --envoy-gateway-config)
                HYPERCONVERGED_ENVOY_GATEWAY_CONFIG=true
                shift
                ;;
            --no-envoy-gateway-config)
                HYPERCONVERGED_ENVOY_GATEWAY_CONFIG=false
                shift
                ;;
            --envoy-gateway-acme)
                HYPERCONVERGED_ENVOY_GATEWAY_CONFIG=true
                HYPERCONVERGED_ENVOY_GATEWAY_ACME=true
                shift
                ;;
            --no-envoy-gateway-acme)
                HYPERCONVERGED_ENVOY_GATEWAY_ACME=false
                shift
                ;;
            --internal-metallb-ip)
                if [ -z "${2:-}" ]; then
                    echo "Option --internal-metallb-ip requires an IP address" >&2
                    exit 1
                fi
                HYPERCONVERGED_INTERNAL_METALLB_IP="$2"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            -*)
                echo "Usage: $0 [-i <list,of,services,to,include>]"
                echo "       [-e <list,of,services,to,exclude>]"
                echo "       [-x]"
                echo "       [--envoy-gateway-config]"
                echo "       [--envoy-gateway-acme]"
                echo "       [--no-envoy-gateway-acme]"
                echo "       [--internal-metallb-ip <ip-address>]"
                echo ""
                echo "View the openstack-components.yaml for the services available to configure."
                exit 1
                ;;
            *)
                shift
                ;;
        esac
    done

    # Resolve the 'cinder-volume' pseudo service. 'cinder' refers to the
    # control-plane chart only (like any other component); 'cinder-volume'
    # covers the data-plane enablement (lab volume/VG prep, the cinder
    # volumes playbook on labeled storage nodes, volume type/QoS). It can be
    # enabled with '-i cinder-volume' or the legacy
    # HYPERCONVERGED_CINDER_VOLUME=true environment variable, and disabled
    # with '-e cinder-volume' (which wins over both).
    CINDER_VOLUME_ENABLED="${HYPERCONVERGED_CINDER_VOLUME:-false}"
    if isIncluded cinder-volume; then
        CINDER_VOLUME_ENABLED=true
    fi
    if isExcluded cinder-volume; then
        CINDER_VOLUME_ENABLED=false
    fi
    export CINDER_VOLUME_ENABLED
    if [ "${CINDER_VOLUME_ENABLED}" = "true" ]; then
        echo "cinder-volume enabled: cinder control plane + LVM/iSCSI data plane (volumes playbook, volume type/QoS)"
    fi

    # Resolve the 'manila-share' pseudo service. 'manila' refers to the
    # control-plane chart only; 'manila-share' covers the full enablement
    # (secret prerequisites, service image build, pre/post deploy incl. share
    # type). It can be enabled with '-i manila-share' or the legacy
    # HYPERCONVERGED_MANILA_SHARE=true environment variable, and disabled with
    # '-e manila-share' (which wins over both). Like cinder-volume, the
    # implied control plane is installed by the enablement step (deployManila
    # runs install.sh --service manila after pre_deploy) - NOT by adding manila to the
    # batch - so the chart is installed once, after its preconf, instead of a
    # bare batch install followed by an upgrade.
    MANILA_SHARE_ENABLED="${HYPERCONVERGED_MANILA_SHARE:-false}"
    if isIncluded manila-share; then
        MANILA_SHARE_ENABLED=true
    fi
    if isExcluded manila-share; then
        MANILA_SHARE_ENABLED=false
    fi
    export MANILA_SHARE_ENABLED
    if [ "${MANILA_SHARE_ENABLED}" = "true" ]; then
        echo "manila-share enabled: manila control plane + share enablement (secret prerequisites, service image build, share type)"
    fi

    # Resolve barbican-hsm pseudo service. It can be enabled with '-i barbican-hsm'
    # or the legacy HYPERCONVERGED_BARBICAN_HSM=true environment variable, and disabled
    # with '-e barbican-hsm' (which wins over both).
    BARBICAN_HSM_ENABLED="${HYPERCONVERGED_BARBICAN_HSM:-false}"
    if isIncluded barbican-hsm; then
        BARBICAN_HSM_ENABLED=true
    fi
    if isExcluded barbican-hsm; then
        BARBICAN_HSM_ENABLED=false
    fi
    export BARBICAN_HSM_ENABLED
    if [ "${BARBICAN_HSM_ENABLED}" = "true" ]; then
        echo "barbican-hsm enabled"
    fi

    export RUN_EXTRAS
    export INCLUDE_LIST
    export EXCLUDE_LIST
    export HYPERCONVERGED_ENVOY_GATEWAY_CONFIG
    export HYPERCONVERGED_ENVOY_GATEWAY_ACME
    export HYPERCONVERGED_INTERNAL_METALLB_IP
}

function isIncluded() {
    # Check whether a component was named in the -i include list.
    # Usage: isIncluded <component>
    local component
    local item
    component=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    for item in "${INCLUDE_LIST[@]}"; do
        if [ "$(printf '%s' "${item}" | tr '[:upper:]' '[:lower:]')" = "${component}" ]; then
            return 0
        fi
    done
    return 1
}

function isExcluded() {
    # Check whether a component was excluded via -e. Used to let the exclude
    # list override component-specific extras (-x) steps, e.g.
    # `-x -e octavia` runs the extras but skips the Octavia preconf/install.
    # Usage: isExcluded <component>
    local component
    local item
    component=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    for item in "${EXCLUDE_LIST[@]}"; do
        if [ "$(printf '%s' "${item}" | tr '[:upper:]' '[:lower:]')" = "${component}" ]; then
            return 0
        fi
    done
    return 1
}

function ensureSshAgentKey() {
    # Ensure the given private key is available in the user's ssh-agent
    # without blindly running ssh-add:
    #   - If no agent is reachable, fail fast with clear guidance.
    #   - If the key is already loaded (e.g. users of 1Password or other
    #     custom agents that do not support ssh-add), leave the agent alone.
    #   - Otherwise attempt ssh-add and fail with guidance if the agent
    #     refuses it.
    # Usage: ensureSshAgentKey <path-to-private-key.pem>
    local key_pem="$1"
    local agent_status=0
    local key_fp

    # ssh-add -l exit codes: 0 = keys listed, 1 = agent reachable but empty,
    # >=2 = cannot connect to the agent socket.
    ssh-add -l >/dev/null 2>&1 || agent_status=$?

    if [ "${agent_status}" -ge 2 ]; then
        echo "ERROR: Cannot connect to an ssh-agent (SSH_AUTH_SOCK=${SSH_AUTH_SOCK:-unset})." >&2
        echo "       The lab relies on agent forwarding to reach cluster nodes, so a" >&2
        echo "       running agent with ${key_pem} loaded is required." >&2
        echo "       Start one with:  eval \"\$(ssh-agent)\" && ssh-add ${key_pem}" >&2
        echo "       1Password/custom agent users: export the agent socket via" >&2
        echo "       SSH_AUTH_SOCK and make sure the key is available in the agent." >&2
        exit 1
    fi

    # Skip ssh-add when the key is already loaded (fingerprint match).
    key_fp=$(ssh-keygen -lf "${key_pem}" 2>/dev/null | awk '{print $2}')
    if [ -n "${key_fp}" ] && ssh-add -l 2>/dev/null | grep -qF "${key_fp}"; then
        echo "SSH key ${key_pem} already present in ssh-agent; skipping ssh-add."
        return 0
    fi

    if ! ssh-add "${key_pem}"; then
        echo "ERROR: ssh-add failed to load ${key_pem} into the running agent." >&2
        if [ "${agent_status}" -eq 1 ]; then
            echo "       The agent reported no identities at all. If you use 1Password" >&2
            echo "       (or another locking agent), the vault may be locked - unlock" >&2
            echo "       it and re-run. If the key is already stored in the agent, no" >&2
            echo "       other action is needed." >&2
        else
            echo "       The agent lists identities but none match this key" >&2
            echo "       (fingerprint ${key_fp:-unknown}). If your agent does not" >&2
            echo "       support ssh-add (e.g. 1Password), add the key through the" >&2
            echo "       agent's own tooling, then re-run." >&2
        fi
        exit 1
    fi
}

function writeOpenstackComponentsConfig() {
    # Write OpenStack components configuration file
    # Usage: writeOpenstackComponentsConfig [output_path]
    local output_path="${1:-/tmp/openstack-components.yaml}"
    local os_config="${2}"

    echo "Writing OpenStack components configuration to ${output_path}"

    INCLUDE_LIST=($INCLUDE_LIST)
    EXCLUDE_LIST=($EXCLUDE_LIST)

    echo -e "${os_config}" | tee "${output_path}"

    # Only flip keys that exist in the base components file. The include and
    # exclude lists may also carry lab pseudo services (cinder-volume,
    # manila-share, k9s) that are resolved by the lab scripts themselves;
    # writing them here would pollute the components file, which is consumed
    # by callers beyond the hyperconverged lab and must only contain real
    # service names.
    for option in "${INCLUDE_LIST[@]}"; do
        if [ "$(yq ".components | has(\"${option}\")" "${output_path}")" = "true" ]; then
            echo "include option: ${option}"
            yq -i ".components.${option} = true" "${output_path}"
        else
            echo "include option: ${option} (lab pseudo service, not written to components file)"
        fi
    done
    for option in "${EXCLUDE_LIST[@]}"; do
        if [ "$(yq ".components | has(\"${option}\")" "${output_path}")" = "true" ]; then
            echo "exclude option: ${option}"
            yq -i ".components.${option} = false" "${output_path}"
        else
            echo "exclude option: ${option} (lab pseudo service, not written to components file)"
        fi
    done
    cat ${output_path}
}

function promptForCommonInputs() {
    # Prompt for common user inputs (ACME_EMAIL, GATEWAY_DOMAIN, OS_CLOUD, OS_FLAVOR)

    if [ -z "${ACME_EMAIL}" ]; then
        read -rp "Enter a valid email address for use with ACME, press enter to skip: " ACME_EMAIL
    fi
    ACME_EMAIL="${ACME_EMAIL:-example@aol.com}"
    export ACME_EMAIL

    if [ -z "${GATEWAY_DOMAIN}" ]; then
        echo "The domain name for the gateway is required, if you do not have a domain name press enter to use the default"
        read -rp "Enter the domain name for the gateway [cluster.local]: " GATEWAY_DOMAIN
        export GATEWAY_DOMAIN="${GATEWAY_DOMAIN:-cluster.local}"
    fi

    if [ -z "${OS_CLOUD}" ]; then
        read -rp "Enter name of the cloud configuration used for this build [default]: " OS_CLOUD
        export OS_CLOUD="${OS_CLOUD:-default}"
    fi

    if [ -z "${OS_FLAVOR}" ]; then
        # List compatible flavors
        FLAVORS=$(openstack flavor list --min-ram 16000 --min-disk 100 --sort-column Name -c Name -c RAM -c Disk -c VCPUs -f json)
        DEFAULT_OS_FLAVOR=$(echo "${FLAVORS}" | jq -r '[.[] | select( all(.RAM; . < 24576) )] | .[0].Name')
        echo "The following flavors are available for use with this build"
        echo "${FLAVORS}" | jq -r '["Name", "RAM", "Disk", "VCPUs"], (.[] | [.Name, .RAM, .Disk, .VCPUs]) | @tsv' | column -t
        read -rp "Enter name of the flavor to use for the instances [${DEFAULT_OS_FLAVOR}]: " OS_FLAVOR
        export OS_FLAVOR=${OS_FLAVOR:-${DEFAULT_OS_FLAVOR}}
    fi
}

#############################################################################
# OpenStack Infrastructure Functions
#############################################################################

function createRouter() {
    # Create router with external gateway
    if ! openstack router show ${LAB_NAME_PREFIX}-router 2>/dev/null; then
        openstack router create ${LAB_NAME_PREFIX}-router --external-gateway PUBLICNET
    fi
}

function createNetworks() {
    # Create management network
    if ! openstack network show ${LAB_NAME_PREFIX}-net 2>/dev/null; then
        openstack network create ${LAB_NAME_PREFIX}-net \
            --mtu ${LAB_NETWORK_MTU}
    fi

    # Create management subnet
    if ! TENANT_SUB_NETWORK_ID=$(openstack subnet show ${LAB_NAME_PREFIX}-subnet -f json 2>/dev/null | jq -r '.id'); then
        echo "Creating the ${LAB_NAME_PREFIX}-subnet"
        TENANT_SUB_NETWORK_ID=$(
            openstack subnet create ${LAB_NAME_PREFIX}-subnet \
                --network ${LAB_NAME_PREFIX}-net \
                --subnet-range 192.168.100.0/24 \
                --dns-nameserver 1.1.1.1 \
                --dns-nameserver 1.0.0.1 \
                -f json | jq -r '.id'
        )
    fi
    export TENANT_SUB_NETWORK_ID

    # Add subnet to router
    if ! openstack router show ${LAB_NAME_PREFIX}-router -f json 2>/dev/null | jq -r '.interfaces_info[].subnet_id' | grep -q ${TENANT_SUB_NETWORK_ID}; then
        openstack router add subnet ${LAB_NAME_PREFIX}-router ${LAB_NAME_PREFIX}-subnet
    fi

    # Create compute network (no port security for flat provider network)
    if ! openstack network show ${LAB_NAME_PREFIX}-compute-net 2>/dev/null; then
        openstack network create ${LAB_NAME_PREFIX}-compute-net \
            --disable-port-security \
            --mtu ${LAB_NETWORK_MTU}
    fi

    # Create compute subnet (no DHCP)
    if ! TENANT_COMPUTE_SUB_NETWORK_ID=$(openstack subnet show ${LAB_NAME_PREFIX}-compute-subnet -f json 2>/dev/null | jq -r '.id'); then
        echo "Creating the ${LAB_NAME_PREFIX}-compute-subnet"
        TENANT_COMPUTE_SUB_NETWORK_ID=$(
            openstack subnet create ${LAB_NAME_PREFIX}-compute-subnet \
                --network ${LAB_NAME_PREFIX}-compute-net \
                --subnet-range 192.168.102.0/24 \
                --no-dhcp -f json | jq -r '.id'
        )
    fi
    export TENANT_COMPUTE_SUB_NETWORK_ID

    # Add compute subnet to router
    if ! openstack router show ${LAB_NAME_PREFIX}-router -f json | jq -r '.interfaces_info[].subnet_id' | grep -q ${TENANT_COMPUTE_SUB_NETWORK_ID} 2>/dev/null; then
        openstack router add subnet ${LAB_NAME_PREFIX}-router ${LAB_NAME_PREFIX}-compute-subnet
    fi
}

function createCommonSecurityGroups() {
    # Create HTTP/HTTPS security group
    if ! openstack security group show ${LAB_NAME_PREFIX}-http-secgroup 2>/dev/null; then
        openstack security group create ${LAB_NAME_PREFIX}-http-secgroup
    fi

    if ! openstack security group show ${LAB_NAME_PREFIX}-http-secgroup -f json 2>/dev/null | jq -r '.rules[].port_range_max' | grep -q 443; then
        openstack security group rule create ${LAB_NAME_PREFIX}-http-secgroup \
            --protocol tcp \
            --ingress \
            --remote-ip 0.0.0.0/0 \
            --dst-port 443 \
            --description "https"
    fi
    if ! openstack security group show ${LAB_NAME_PREFIX}-http-secgroup -f json 2>/dev/null | jq -r '.rules[].port_range_max' | grep -q 80; then
        openstack security group rule create ${LAB_NAME_PREFIX}-http-secgroup \
            --protocol tcp \
            --ingress \
            --remote-ip 0.0.0.0/0 \
            --dst-port 80 \
            --description "http"
    fi

    # Create internal traffic security group
    if ! openstack security group show ${LAB_NAME_PREFIX}-secgroup 2>/dev/null; then
        openstack security group create ${LAB_NAME_PREFIX}-secgroup
    fi

    if ! openstack security group show ${LAB_NAME_PREFIX}-secgroup -f json 2>/dev/null | jq -r '.rules[].description' | grep -q "all internal traffic"; then
        openstack security group rule create ${LAB_NAME_PREFIX}-secgroup \
            --protocol any \
            --ingress \
            --remote-ip 192.168.100.0/24 \
            --description "all internal traffic"
    fi
}

function createMetalLBPort() {
    # Create MetalLB VIP port and floating IP
    if ! METAL_LB_IP=$(openstack port show ${LAB_NAME_PREFIX}-metallb-vip-0-port -f json 2>/dev/null | jq -r '.fixed_ips[0].ip_address'); then
        echo "Creating the MetalLB VIP port"
        METAL_LB_IP=$(openstack port create --security-group ${LAB_NAME_PREFIX}-http-secgroup --network ${LAB_NAME_PREFIX}-net ${LAB_NAME_PREFIX}-metallb-vip-0-port -f json | jq -r '.fixed_ips[0].ip_address')
    fi
    export METAL_LB_IP

    METAL_LB_PORT_ID=$(openstack port show ${LAB_NAME_PREFIX}-metallb-vip-0-port -f value -c id)
    export METAL_LB_PORT_ID

    if ! METAL_LB_VIP=$(openstack floating ip list --port ${METAL_LB_PORT_ID} -f json 2>/dev/null | jq -r '.[]."Floating IP Address"'); then
        echo "Creating the MetalLB VIP floating IP"
        METAL_LB_VIP=$(openstack floating ip create PUBLICNET --port ${METAL_LB_PORT_ID} -f json | jq -r '.floating_ip_address')
    elif [ -z "${METAL_LB_VIP}" ]; then
        METAL_LB_VIP=$(openstack floating ip create PUBLICNET --port ${METAL_LB_PORT_ID} -f json | jq -r '.floating_ip_address')
    fi
    export METAL_LB_VIP

    if [ "${HYPERCONVERGED_ENVOY_GATEWAY_CONFIG:-false}" = "true" ]; then
        echo "Envoy gateway config mode enabled; preparing an internal MetalLB VIP"
        if [ -n "${HYPERCONVERGED_INTERNAL_METALLB_IP:-}" ]; then
            METAL_LB_INTERNAL_IP="${HYPERCONVERGED_INTERNAL_METALLB_IP}"
            if ! openstack port show ${LAB_NAME_PREFIX}-metallb-internal-vip-0-port >/dev/null 2>&1; then
                echo "Creating the internal MetalLB VIP port with fixed IP ${METAL_LB_INTERNAL_IP}"
                openstack port create \
                    --security-group ${LAB_NAME_PREFIX}-http-secgroup \
                    --network ${LAB_NAME_PREFIX}-net \
                    --fixed-ip ip-address=${METAL_LB_INTERNAL_IP} \
                    ${LAB_NAME_PREFIX}-metallb-internal-vip-0-port >/dev/null
            fi
        elif ! METAL_LB_INTERNAL_IP=$(openstack port show ${LAB_NAME_PREFIX}-metallb-internal-vip-0-port -f json 2>/dev/null | jq -r '.fixed_ips[0].ip_address'); then
            echo "Creating the internal MetalLB VIP port"
            METAL_LB_INTERNAL_IP=$(openstack port create --security-group ${LAB_NAME_PREFIX}-http-secgroup --network ${LAB_NAME_PREFIX}-net ${LAB_NAME_PREFIX}-metallb-internal-vip-0-port -f json | jq -r '.fixed_ips[0].ip_address')
        fi
        export METAL_LB_INTERNAL_IP
    fi
}

function createComputePorts() {
    # Create compute network ports for flat test network
    echo "Creating pre-defined compute ports for the flat test network"
    for i in {100..109}; do
        if ! openstack port show ${LAB_NAME_PREFIX}-0-compute-float-${i}-port 2>/dev/null; then
            openstack port create --network ${LAB_NAME_PREFIX}-compute-net \
                --disable-port-security \
                --fixed-ip ip-address="192.168.102.${i}" \
                ${LAB_NAME_PREFIX}-0-compute-float-${i}-port
        fi
    done

    # Create compute ports for each node
    if ! COMPUTE_0_PORT=$(openstack port show ${LAB_NAME_PREFIX}-0-compute-port -f value -c id 2>/dev/null); then
        export COMPUTE_0_PORT=$(
            openstack port create --network ${LAB_NAME_PREFIX}-compute-net \
                --no-fixed-ip \
                --disable-port-security \
                -f value \
                -c id \
                ${LAB_NAME_PREFIX}-0-compute-port
        )
    fi
    export COMPUTE_0_PORT

    if ! COMPUTE_1_PORT=$(openstack port show ${LAB_NAME_PREFIX}-1-compute-port -f value -c id 2>/dev/null); then
        export COMPUTE_1_PORT=$(
            openstack port create --network ${LAB_NAME_PREFIX}-compute-net \
                --no-fixed-ip \
                --disable-port-security \
                -f value \
                -c id \
                ${LAB_NAME_PREFIX}-1-compute-port
        )
    fi
    export COMPUTE_1_PORT

    if ! COMPUTE_2_PORT=$(openstack port show ${LAB_NAME_PREFIX}-2-compute-port -f value -c id 2>/dev/null); then
        export COMPUTE_2_PORT=$(
            openstack port create --network ${LAB_NAME_PREFIX}-compute-net \
                --no-fixed-ip \
                --disable-port-security \
                -f value \
                -c id \
                ${LAB_NAME_PREFIX}-2-compute-port
        )
    fi
    export COMPUTE_2_PORT
}

#############################################################################
# Genestack Configuration Functions
#############################################################################

function prepareJumpHostSource() {
    # Prepare the jump host with the Genestack source code
    # Usage: cloneGenestackOnJumpHost

    local DEV_PATH="$(readlink -fn ${SCRIPT_DIR}/../../)"

    if [ "${HYPERCONVERGED_DEV:-false}" = "true" ]; then
        if [ ! -d "${DEV_PATH}" ]; then
            echo "HYPERCONVERGED_DEV is true, but we've failed to determine the base genestack directory"
            exit 1
        fi

        _ssh "while sudo fuser /var/{lib/{dpkg,apt/lists},cache/apt/archives}/lock >/dev/null 2>&1; do echo 'Waiting for apt locks to be released...'; sleep 5; done && sudo apt-get update && sudo apt install -y rsync git && sudo mkdir -p /opt/genestack && sudo chown ${SSH_USERNAME}:${SSH_USERNAME} /opt/genestack"

        echo "Copying the development source code to the jump host"
        # Exclude .git: when DEV_PATH is a git *worktree*, .git is a pointer file
        # (gitdir: .../worktrees/<name>) that cannot resolve on the remote and
        # poisons EVERY git invocation whose cwd is inside /opt/genestack
        # (e.g. ansible.builtin.git tasks fail with "not a git repository").
        # Pinned submodules are reconstructed explicitly below instead.
        rsync -avz \
            --exclude='.git' \
            --exclude='.github' \
            --exclude='.idea' \
            --exclude='.venv' \
            -e "ssh ${SSH_OPTS_STR}" \
            "${DEV_PATH}/" "${SSH_TARGET}:/opt/genestack/"

        # Remove a stale .git pointer file rsync'd by older versions of this
        # script (a real .git directory from the clone flow is left alone).
        _ssh 'if [ -f /opt/genestack/.git ]; then sudo rm -f /opt/genestack/.git; fi'
#        reconstructSubmodulesOnJumpHost "${DEV_PATH}" "/opt/genestack"
    else
        cloneGenestackOnJumpHost
    fi
}

function reconstructSubmodulesOnJumpHost() {
    # Rebuild each pinned submodule on the jump host directly from .gitmodules
    # metadata + the parent tree's gitlink SHAs, without relying on `git
    # submodule` (which needs a working parent .git). This makes dev-mode work
    # when the local source is a git worktree, and also handles submodules that
    # are not checked out locally.
    # Usage: reconstructSubmodulesOnJumpHost <dev_path> [dest_root]
    local dev_path="$1"
    local dest_root="${2:-/opt/genestack}"
    local manifest

    if [ ! -f "${dev_path}/.gitmodules" ]; then
        return 0
    fi

    # Build a "path<TAB>url<TAB>sha" manifest, one line per submodule.
    manifest="$(
        git -C "${dev_path}" config -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null |
        while read -r key sm_path; do
            local name url sha
            name=${key#submodule.}
            name=${name%.path}
            url=$(git -C "${dev_path}" config -f .gitmodules "submodule.${name}.url" 2>/dev/null)
            sha=$(git -C "${dev_path}" ls-tree HEAD "${sm_path}" 2>/dev/null | awk '{print $3}')
            if [ -n "${url}" ] && [ -n "${sha}" ]; then
                printf '%s\t%s\t%s\n' "${sm_path}" "${url}" "${sha}"
            fi
        done
    )"

    if [ -z "${manifest}" ]; then
        echo "No pinned submodules resolved from .gitmodules; skipping remote submodule reconstruction."
        return 0
    fi

    echo "Reconstructing pinned submodules on the jump host (worktree-safe):"
    printf '%s\n' "${manifest}" | sed 's/^/  - /'

    _ssh bash <<EOC
set -e
while IFS=\$'\t' read -r sm_path sm_url sm_sha; do
    [ -z "\${sm_path}" ] && continue
    dest="${dest_root}/\${sm_path}"
    if [ -e "\${dest}/.git" ] && sudo git -C "\${dest}" rev-parse --verify --quiet "\${sm_sha}^{commit}" >/dev/null 2>&1; then
        sudo git -C "\${dest}" checkout --quiet "\${sm_sha}"
        echo "  \${sm_path}: already present, checked out \${sm_sha}"
        continue
    fi
    echo "  \${sm_path}: cloning \${sm_url} @ \${sm_sha}"
    sudo rm -rf "\${dest}"
    sudo git clone --quiet "\${sm_url}" "\${dest}"
    sudo git -C "\${dest}" checkout --quiet "\${sm_sha}"
done <<'MANIFEST'
${manifest}
MANIFEST
EOC
}

function writeMetalLBConfig() {
    # Write MetalLB configuration
    # Usage: writeMetalLBConfig <metal_lb_ip> [config_path] [internal_metal_lb_ip]
    local metal_lb_ip="$1"
    local config_path="${2:-/etc/genestack/manifests/metallb/metallb-openstack-service-lb.yml}"
    local internal_metal_lb_ip="${3:-}"

    cat > "${config_path}" <<EOF
---
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: gateway-api-external
  namespace: metallb-system
spec:
  addresses:
    - ${metal_lb_ip}/32
  autoAssign: false
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: openstack-external-advertisement
  namespace: metallb-system
spec:
  ipAddressPools:
    - gateway-api-external
EOF

    if [ -n "${internal_metal_lb_ip}" ]; then
        cat >> "${config_path}" <<EOF
---
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: gateway-api-internal
  namespace: metallb-system
spec:
  addresses:
    - ${internal_metal_lb_ip}/32
  autoAssign: false
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: openstack-internal-advertisement
  namespace: metallb-system
spec:
  ipAddressPools:
    - gateway-api-internal
EOF
    fi
}

function writeEnvoyGatewayConfig() {
    # Write config-mode Envoy Gateway configuration for hyperconverged labs
    # Usage: writeEnvoyGatewayConfig <gateway_domain> [config_path]
    local gateway_domain="$1"
    local config_path="${2:-/etc/genestack/envoy-gateways.yaml}"
    local acme_enabled="${HYPERCONVERGED_ENVOY_GATEWAY_ACME:-false}"
    local external_issuer="flex-gateway-issuer"
    local external_routes=(
        barbican blazar cinder cloudformation cloudkitty designate freezer glance
        gnocchi heat ironic keystone magnum manila masakari metadata neutron nova
        novnc octavia placement skyline trove zaqar
    )
    local route

    if [ "${acme_enabled}" = "true" ]; then
        if [ -z "${ACME_EMAIL:-}" ]; then
            echo "HYPERCONVERGED_ENVOY_GATEWAY_ACME=true requires ACME_EMAIL" >&2
            exit 1
        fi
        external_issuer="letsencrypt-prod"
    fi

    {
        cat <<EOF
domain: ${gateway_domain}

EOF

        if [ "${acme_enabled}" = "true" ]; then
            cat <<EOF
acme:
  enabled: true
  email: ${ACME_EMAIL}
  issuer: letsencrypt-prod
  gateway: external

EOF
        fi

        cat <<EOF
gateways:
  external:
    enabled: true
    namespace: envoy-gateway
    type: external
    domain: ${gateway_domain}
    gateway_class: external-eg
    issuer: ${external_issuer}
    metallb_pool: gateway-api-external
    certificate_secret: wildcard-external-tls-secret

  internal:
    enabled: true
    namespace: envoy-gateway
    type: internal
    domain: internal.${gateway_domain}
    gateway_class: internal-eg
    issuer: flex-gateway-issuer
    metallb_pool: gateway-api-internal
    certificate_secret: wildcard-internal-tls-secret

routes:
EOF

        for route in "${external_routes[@]}"; do
            cat <<EOF
  - name: ${route}
    exposure: external
EOF
            if [ "${acme_enabled}" = "true" ]; then
                cat <<EOF
    section_name: ${route}-https
EOF
            fi
        done

        cat <<EOF
  - name: alertmanager
    exposure: internal
    section_name: cluster-tls
  - name: grafana
    exposure: internal
  - name: longhorn
    exposure: internal
    namespace: longhorn-system
    service: longhorn-frontend
    service_namespace: longhorn-system
    port: 80
    hostname: longhorn.internal.${gateway_domain}
    section_name: cluster-tls
  - name: loki
    exposure: internal
  - name: prometheus
    exposure: internal
    section_name: cluster-tls
EOF
    } > "${config_path}"
}

function writeServiceHelmOverrides() {
    # Write all OpenStack service Helm overrides for lab environment
    # These are minimal resource configurations suitable for lab deployments

    local config_base="${1:-/etc/genestack/helm-configs}"
    # Ensure per-service override directories exist before writing files.
    mkdir -p \
      "${config_base}/envoyproxy-gateway" \
      "${config_base}/barbican" \
      "${config_base}/blazar" \
      "${config_base}/cinder" \
      "${config_base}/cloudkitty" \
      "${config_base}/freezer" \
      "${config_base}/glance" \
      "${config_base}/gnocchi" \
      "${config_base}/heat" \
      "${config_base}/keystone" \
      "${config_base}/magnum" \
      "${config_base}/manila" \
      "${config_base}/masakari" \
      "${config_base}/neutron" \
      "${config_base}/nova" \
      "${config_base}/octavia" \
      "${config_base}/ovn-backup" \
      "${config_base}/placement" \
      "${config_base}/trove" \
      "${config_base}/zaqar"

    local oslo_messaging_notifications_driver="noop"
    if [[ "${HYPERCONVERGED_TELEMETRY_SETUP}" = "true" ]]; then
        oslo_messaging_notifications_driver="messagingv2"
    fi

    if [ ! -f "${config_base}/envoyproxy-gateway/envoyproxy-gateway-helm-overrides.yaml" ]; then
        cat > "${config_base}/envoyproxy-gateway/envoyproxy-gateway-helm-overrides.yaml" <<EOF
---
EOF
    fi

    if [ ! -f "${config_base}/barbican/barbican-helm-overrides.yaml" ]; then
        if [[ "${BARBICAN_HSM_ENABLED:-false}" = "true" ]] || [[ "${HYPERCONVERGED_BARBICAN_HSM:-false}" = "true" ]]; then
            cat > "${config_base}/barbican/barbican-helm-overrides.yaml" <<EOF
---
pod:
  security_context:
    barbican_api:
      pod:
        runAsUser: 42424
        fsGroup: 42424
  resources:
    enabled: false

  mounts:
    barbican_api:
      barbican_api:
        volumeMounts:
          - name: softhsm-tokens
            mountPath: /var/lib/softhsm/tokens
          - name: softhsm-config
            mountPath: /etc/softhsm/softhsm2.conf
            subPath: softhsm2.conf
        volumes:
          - name: softhsm-tokens
            persistentVolumeClaim:
              claimName: barbican-softhsm-tokens
          - name: softhsm-config
            configMap:
              name: barbican-softhsm-config

conf:
  barbican_api_uwsgi:
    uwsgi:
      processes: 4
  barbican:
    oslo_messaging_notifications:
      driver: noop
    secretstore:
      enabled_secretstore_plugins:
        - store_crypto
    crypto:
      enabled_crypto_plugins:
        type: multistring
        values:
          - p11_crypto
          - simple_crypto
    p11_crypto_plugin:
      library_path: "/usr/lib/softhsm/libsofthsm2.so"
      token_labels:
        - "barbican_token"
      mkek_label: "barbican_mkek"
      mkek_length: 32
      hmac_label: "barbican_hmac"
      hmac_key_type: CKK_GENERIC_SECRET
      hmac_keygen_mechanism: CKM_GENERIC_SECRET_KEY_GEN
      hmac_mechanism: CKM_SHA256_HMAC
      key_wrap_mechanism: CKM_AES_KEY_WRAP_PAD
      key_wrap_generate_iv: false
      rw_session: true
EOF
            # Create ConfigMap for softhsm2.conf
            kubectl apply --namespace openstack -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: barbican-softhsm-config
  namespace: openstack
data:
  softhsm2.conf: |
    # SoftHSM v2 configuration file
    directories.tokendir = /var/lib/softhsm/tokens
    objectstore.backend = file
    log.level = INFO
EOF
            # Create PVC for SoftHSM2 token persistence
            kubectl apply --namespace openstack -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: barbican-softhsm-tokens
  namespace: openstack
spec:
  accessModes:
    - ReadWriteMany
  resources:
    requests:
      storage: 100Mi
EOF
        elif [ "${CINDER_VOLUME_ENABLED:-false}" = "true" ]; then
            cat > "${config_base}/barbican/barbican-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false

conf:
  barbican_api_uwsgi:
    uwsgi:
      processes: 4
  barbican:
    oslo_messaging_notifications:
      driver: noop
EOF
        else
            cat > "${config_base}/barbican/barbican-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false

conf:
  barbican_api_uwsgi:
    uwsgi:
      processes: 1
  barbican:
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
EOF
        fi
    fi

    if [ ! -f "${config_base}/blazar/blazar-helm-overrides.yaml" ]; then
        cat > "${config_base}/blazar/blazar-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false

conf:
  blazar_api_uwsgi:
    uwsgi:
      processes: 1
  blazar:
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
EOF
    fi

    if [ ! -f "${config_base}/cinder/cinder-helm-overrides.yaml" ]; then
        if [ "${CINDER_VOLUME_ENABLED:-false}" = "true" ]; then
            cat > "${config_base}/cinder/cinder-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: true
    api:
      requests:
        cpu: "1"
        memory: "1Gi"
      limits:
        cpu: "2"
        memory: "2Gi"
    scheduler:
      requests:
        cpu: "1"
        memory: "1Gi"
      limits:
        cpu: "2"
        memory: "2Gi"
conf:
  policy:
    "volume_extension:types_extra_specs:read_sensitive": "rule:xena_system_admin_or_project_reader"
    "volume_extension:qos_specs_manage:get_all": "rule:xena_system_admin_or_project_member"
    "volume_extension:qos_specs_manage:get": "rule:xena_system_admin_or_project_member"
  cinder:
    DEFAULT:
      osapi_volume_workers: 2
      rpc_response_timeout: 300
      enabled_backends: "lvmdriver-1"
      default_volume_type: "Standard"
      default_availability_zone: "az1"
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
  backends:
    lvmdriver-1:
      image_volume_cache_enabled: true
      iscsi_iotype: fileio
      iscsi_num_targets: 100
      lvm_type: default
      target_helper: tgtadm
      target_port: 3260
      target_protocol: iscsi
      volume_backend_name: LVM_iSCSI
      volume_clear: zero
      volume_driver: cinder_rxt.rackspace.RXTLVM
      volume_group: cinder-volumes-1
      volume_clear_size: 128
  cinder_api_uwsgi:
    uwsgi:
      processes: 2
      threads: 1
EOF
        else
            cat > "${config_base}/cinder/cinder-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  cinder:
    DEFAULT:
      osapi_volume_workers: 1
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
  cinder_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
        fi
    fi

    if [ ! -f "${config_base}/glance/glance-helm-overrides.yaml" ]; then
        cat > "${config_base}/glance/glance-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  glance:
    DEFAULT:
      workers: 2
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
  glance_api_uwsgi:
    uwsgi:
      processes: 1
volume:
  class_name: general
  size: 20Gi
EOF
    fi

    if [ ! -f "${config_base}/gnocchi/gnocchi-helm-overrides.yaml" ]; then
        cat > "${config_base}/gnocchi/gnocchi-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  gnocchi:
    metricd:
      workers: 1
  gnocchi_api_wsgi:
    wsgi:
      processes: 1
      threads: 1
EOF
    fi

    if [ ! -f "${config_base}/heat/heat-helm-overrides.yaml" ]; then
        cat > "${config_base}/heat/heat-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  heat:
    DEFAULT:
      num_engine_workers: 1
    heat_api:
      workers: 1
    heat_api_cloudwatch:
      workers: 1
    heat_api_cfn:
      workers: 1
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
  heat_api_cfn_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
  heat_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
    fi

    if [ ! -f "${config_base}/keystone/keystone-helm-overrides.yaml" ]; then
        cat > "${config_base}/keystone/keystone-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  keystone_api_wsgi:
    wsgi:
      processes: 1
      threads: 1
  keystone:
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
EOF
    fi

    if [ ! -f "${config_base}/neutron/neutron-helm-overrides.yaml" ]; then
        cat > "${config_base}/neutron/neutron-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  neutron:
    DEFAULT:
      api_workers: 1
      rpc_workers: 1
      rpc_state_report_workers: 1
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
EOF
    fi

    if [ ! -f "${config_base}/magnum/magnum-helm-overrides.yaml" ]; then
        cat > "${config_base}/magnum/magnum-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  magnum:
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
  magnum_api_uwsgi:
    uwsgi:
      # Magnum 22.0.0 no longer installs the magnum-api-wsgi script.
      module: magnum.wsgi.api:application
      processes: 1
      threads: 1
      wsgi-file: null
  paste:
    composite:main:
      paste.composite_factory: magnum.api:root_app_factory
      /: api
      /healthcheck: healthcheck
    pipeline:api:
      pipeline: cors http_proxy_to_wsgi request_id osprofiler authtoken api_v1
    app:healthcheck:
      paste.app_factory: oslo_middleware:Healthcheck.app_factory
      backends: disable_by_file
      disable_by_file_path: /etc/magnum/healthcheck_disable
    filter:http_proxy_to_wsgi:
      paste.filter_factory: oslo_middleware.http_proxy_to_wsgi:HTTPProxyToWSGI.factory
      oslo_config_project: magnum
    filter:osprofiler:
      paste.filter_factory: magnum.common.profiler:WsgiMiddleware.factory
    # Remove the chart's obsolete filter-based PasteDeploy topology.
    pipeline:main: null
    filter:healthcheck: null
EOF
    fi

    if [ ! -f "${config_base}/nova/nova-helm-overrides.yaml" ]; then
        if [ "${CINDER_VOLUME_ENABLED:-false}" = "true" ]; then
            cat > "${config_base}/nova/nova-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  enable_iscsi: true
  nova:
    DEFAULT:
      osapi_compute_workers: 1
      metadata_workers: 1
    conductor:
      workers: 1
    schedule:
      workers: 1
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
    libvirt:
      virt_type: qemu
      images_type: qcow2
      images_path: /var/lib/nova/instances
  nova_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
  nova_metadata_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
        else
            cat > "${config_base}/nova/nova-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  enable_iscsi: false
  nova:
    DEFAULT:
      osapi_compute_workers: 1
      metadata_workers: 1
    conductor:
      workers: 1
    schedule:
      workers: 1
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
    libvirt:
      virt_type: qemu
      images_type: qcow2
      images_path: /var/lib/nova/instances
  nova_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
  nova_metadata_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
        fi
    fi

    if [ ! -f "${config_base}/octavia/octavia-helm-overrides.yaml" ]; then
        cat > "${config_base}/octavia/octavia-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  octavia:
    DEFAULT:
      debug: true
    oslo_messaging_notifications:
      driver: ${oslo_messaging_notifications_driver}
    controller_worker:
      loadbalancer_topology: SINGLE
      workers: 1
  octavia_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
    fi

    if [ ! -f "${config_base}/placement/placement-helm-overrides.yaml" ]; then
        cat > "${config_base}/placement/placement-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  placement:
    oslo_messaging_notifications:
      driver: noop
  placement_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
    fi

    if [ ! -f "${config_base}/masakari/masakari-helm-overrides.yaml" ]; then
        cat > "${config_base}/masakari/masakari-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  masakari:
    oslo_messaging_notifications:
      driver: noop
EOF
    fi

    if [ ! -f "${config_base}/manila/manila-helm-overrides.yaml" ]; then
        cat > "${config_base}/manila/manila-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
bootstrap:
  enabled: false
conf:
  manila:
    oslo_messaging_notifications:
      driver: noop
EOF
    fi

    if [ ! -f "${config_base}/cloudkitty/cloudkitty-helm-overrides.yaml" ]; then
        cat > "${config_base}/cloudkitty/cloudkitty-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  cloudkitty:
    oslo_messaging_notifications:
      driver: noop
  cloudkitty_api_uwsgi:
    uwsgi:
      processes: 1
      threads: 1
EOF
    fi

    if [ ! -f "${config_base}/freezer/freezer-helm-overrides.yaml" ]; then
        cat > "${config_base}/freezer/freezer-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  freezer_api_uwsgi:
    uwsgi:
      processes: 1
  freezer:
    oslo_messaging_notifications:
      driver: noop
EOF
    fi

    if [ ! -f "${config_base}/zaqar/zaqar-helm-overrides.yaml" ]; then
        cat > "${config_base}/zaqar/zaqar-helm-overrides.yaml" <<EOF
---
pod:
  resources:
    enabled: false
conf:
  zaqar_api_uwsgi:
    uwsgi:
      processes: 1
  zaqar:
    oslo_messaging_notifications:
      driver: noop
EOF
    fi

    if [ ! -f "${config_base}/ovn-backup/ovn-backup-helm-overrides.yaml" ]; then
        cat > "${config_base}/ovn-backup/ovn-backup-helm-overrides.yaml" <<EOF
---
prometheus:
  enabled: false
swift:
  enabled: false
  authUrl: ""
  user: ""
EOF
    fi
}

function writeEndpointsConfig() {
    # Write endpoints configuration for external access
    # Usage: writeEndpointsConfig <gateway_domain> [config_path]
    local gateway_domain="$1"
    local config_path="${2:-/etc/genestack/helm-configs/global_overrides/endpoints.yaml}"
    mkdir -p "$(dirname "${config_path}")"

    if [ ! -f "${config_path}" ]; then
        cat > "${config_path}" <<EOF
_region: &region RegionOne

pod:
  resources:
    enabled: false

endpoints:
  baremetal:
    host_fqdn_override:
      public:
        tls: {}
        host: ironic.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  compute:
    host_fqdn_override:
      public:
        tls: {}
        host: nova.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  compute_metadata:
    host_fqdn_override:
      public:
        tls: {}
        host: metadata.${gateway_domain}
    port:
      metadata:
        public: 443
    scheme:
      public: https
  compute_novnc_proxy:
    host_fqdn_override:
      public:
        tls: {}
        host: novnc.${gateway_domain}
    port:
      novnc_proxy:
        public: 443
    scheme:
      public: https
  cloudformation:
    host_fqdn_override:
      public:
        tls: {}
        host: cloudformation.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  cloudwatch:
    host_fqdn_override:
      public:
        tls: {}
        host: cloudwatch.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  container_infra:
    host_fqdn_override:
      public:
        tls: {}
        host: magnum.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  key_manager:
    host_fqdn_override:
      public:
        tls: {}
        host: barbican.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  dashboard:
    host_fqdn_override:
      public:
        tls: {}
        host: horizon.${gateway_domain}
    port:
      web:
        public: 443
    scheme:
      public: https
  metric:
    host_fqdn_override:
      public:
        tls: {}
        host: gnocchi.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  reservation:
    host_fqdn_override:
      public:
        tls: {}
        host: blazar.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  backup:
    host_fqdn_override:
      public:
        tls: {}
        host: freezer.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  rating:
    host_fqdn_override:
      public:
        tls: {}
        host: cloudkitty.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  instance_ha:
    host_fqdn_override:
      public:
        tls: {}
        host: masakari.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  identity:
    host_fqdn_override:
      public:
        tls: {}
        host: keystone.${gateway_domain}
    port:
      api:
        public: 443
        admin: 80
    scheme:
      public: https
  ingress:
    port:
      ingress:
        public: 443
  image:
    host_fqdn_override:
      public:
        tls: {}
        host: glance.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  load_balancer:
    host_fqdn_override:
      public:
        tls: {}
        host: octavia.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  network:
    host_fqdn_override:
      public:
        tls: {}
        host: neutron.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  orchestration:
    host_fqdn_override:
      public:
        tls: {}
        host: heat.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  placement:
    host_fqdn_override:
      public:
        tls: {}
        host: placement.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  share:
    host_fqdn_override:
      public:
        tls: {}
        host: manila.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  sharev2:
    host_fqdn_override:
      public:
        tls: {}
        host: manila.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  volume:
    host_fqdn_override:
      public:
        tls: {}
        host: cinder.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  volumev2:
    host_fqdn_override:
      public:
        tls: {}
        host: cinder.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  volumev3:
    host_fqdn_override:
      public:
        tls: {}
        host: cinder.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  database:
    host_fqdn_override:
      public:
        tls: {}
        host: trove.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  object_store:
    host_fqdn_override:
      public:
        tls: {}
        host: swift.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
  messaging:
    host_fqdn_override:
      public:
        tls: {}
        host: zaqar.${gateway_domain}
    port:
      api:
        public: 443
    scheme:
      public: https
EOF
    fi
}

function initBarbicanHSMKeys() {
    # Initializes SoftHSM2 token + generates MKEK/HMAC keys inside barbican pod.
    # Idempotent — skips if token/keys already exist.
    # Caller (install.sh --service barbican) decides when to invoke this.

    echo "=== Barbican SoftHSM2 Key Initialization ==="

    local hsm_pin token_label library_path mkek_label hmac_label pod token_slots

    hsm_pin="$(kubectl --namespace openstack get secret barbican-hsm-credentials \
        -o jsonpath='{.data.pin}' 2>/dev/null | base64 -d)" || true
    if [[ -z "${hsm_pin}" ]]; then
        echo "ERROR: barbican-hsm-credentials not found."
        echo "       install.sh --service barbican creates this when SoftHSM p11 is enabled."
        return 1
    fi

    library_path="/usr/lib/softhsm/libsofthsm2.so"
    token_label="barbican_token"
    mkek_label="barbican_mkek"
    hmac_label="barbican_hmac"

    echo "Waiting for barbican-api pod..."
    kubectl --namespace openstack wait --for=condition=ready pod \
        -l application=barbican,component=api --timeout=300s || {
        echo "ERROR: Barbican API pod did not become ready." >&2
        return 1
    }

    pod="$(kubectl --namespace openstack get pod \
        -l application=barbican,component=api \
        -o jsonpath='{.items[0].metadata.name}')" || {
        echo "ERROR: Failed to find the Barbican API pod." >&2
        return 1
    }
    if [[ -z "$pod" ]]; then
        echo "ERROR: No Barbican API pod was found." >&2
        return 1
    fi
    echo "Using pod: ${pod}"

    # Initialize SoftHSM2 token
    echo "Checking SoftHSM2 token (${token_label})..."
    token_slots="$(kubectl --namespace openstack exec "${pod}" -- \
        softhsm2-util --show-slots)" || {
        echo "ERROR: Failed to inspect SoftHSM2 tokens." >&2
        return 1
    }
    if ! grep -Fq -- "${token_label}" <<< "$token_slots"; then
        echo "Initializing token..."
        kubectl --namespace openstack exec "${pod}" -- \
            softhsm2-util --init-token --free \
                --label "${token_label}" \
                --pin "${hsm_pin}" \
                --so-pin "${hsm_pin}" || {
            echo "ERROR: Failed to initialize the SoftHSM2 token." >&2
            return 1
        }
    else
        echo "Token exists — OK"
    fi

    # Generate MKEK
    echo "Checking MKEK (${mkek_label})..."
    if kubectl --namespace openstack exec "${pod}" -- \
        barbican-manage hsm check_mkek \
            --library-path "${library_path}" \
            --passphrase "${hsm_pin}" \
            --label "${mkek_label}" 2>/dev/null; then
        echo "MKEK exists — OK"
    else
        echo "Generating MKEK..."
        kubectl --namespace openstack exec "${pod}" -- \
            barbican-manage hsm gen_mkek \
                --library-path "${library_path}" \
                --passphrase "${hsm_pin}" \
                --label "${mkek_label}" \
                --length 32 || {
            echo "ERROR: Failed to generate the Barbican MKEK." >&2
            return 1
        }
    fi

    # Generate HMAC key (SoftHSM + Barbican: CKK_GENERIC_SECRET + CKM_SHA256_HMAC).
    echo "Checking HMAC key (${hmac_label}, CKK_GENERIC_SECRET)..."
    if kubectl --namespace openstack exec "${pod}" -- \
        barbican-manage hsm check_hmac \
            --library-path "${library_path}" \
            --passphrase "${hsm_pin}" \
            --label "${hmac_label}" \
            --key-type CKK_GENERIC_SECRET \
            --hmac-wrap-mechanism CKM_SHA256_HMAC 2>/dev/null; then
        echo "HMAC key exists — OK"
    else
        # Brownfield: an AES HMAC may already exist under this label from the
        # previous init path. SoftHSM cannot use that key with CKM_SHA256_HMAC.
        if kubectl --namespace openstack exec "${pod}" -- \
            barbican-manage hsm check_hmac \
                --library-path "${library_path}" \
                --passphrase "${hsm_pin}" \
                --label "${hmac_label}" \
                --key-type CKK_AES 2>/dev/null; then
            echo "Removing leftover AES HMAC key ${hmac_label}..."
            kubectl --namespace openstack exec "${pod}" -- \
                env HSM_PIN="${hsm_pin}" HMAC_LABEL="${hmac_label}" \
                LIBRARY_PATH="${library_path}" TOKEN_LABEL="${token_label}" \
                python3 -c '
import os
from barbican.plugin.crypto.pkcs11 import PKCS11
p = PKCS11(
    library_path=os.environ["LIBRARY_PATH"],
    login_passphrase=os.environ["HSM_PIN"],
    token_labels=[os.environ["TOKEN_LABEL"]],
    encryption_mechanism="CKM_AES_CBC",
    hmac_mechanism="CKM_SHA256_HMAC",
    key_wrap_mechanism="CKM_AES_KEY_WRAP_PAD",
    key_wrap_gen_iv=False,
)
session = p.get_session()
handle = p.get_key_handle("CKK_AES", os.environ["HMAC_LABEL"], session)
if handle is not None:
    p.destroy_object(handle, session)
    print("Destroyed leftover AES HMAC key")
p.return_session(session)
p.finalize()
' || {
                echo "ERROR: Failed to remove the legacy AES HMAC key." >&2
                return 1
            }
        fi
        echo "Generating HMAC key (CKK_GENERIC_SECRET)..."
        kubectl --namespace openstack exec "${pod}" -- \
            barbican-manage hsm gen_hmac \
                --library-path "${library_path}" \
                --passphrase "${hsm_pin}" \
                --label "${hmac_label}" \
                --key-type CKK_GENERIC_SECRET \
                --length 32 \
                --mechanism CKM_GENERIC_SECRET_KEY_GEN \
                --hmac-wrap-mechanism CKM_SHA256_HMAC || {
            echo "ERROR: Failed to generate the Barbican HMAC key." >&2
            return 1
        }
    fi

    echo "=== SoftHSM2 initialization complete ==="
    return 0
}

function createPostSetupResources() {
    # Create post-setup OpenStack resources (flavor, flat network, subnet)
    # Usage: createPostSetupResources <lab_name_prefix>
    local lab_prefix="$1"

    if command -v openstack >/dev/null 2>&1; then
        echo "OpenStack CLI found"
    else
        echo "Sourcing OpenStack RC file..."
        source /opt/genestack/scripts/genestack.rc
    fi

    echo "Running Generic Genestack post setup..."

    mkdir -p ~/.config/openstack
    if [ ! -f ~/.config/openstack/clouds.yaml ] && sudo test -f /root/.config/openstack/clouds.yaml; then
        sudo cp /root/.config/openstack/clouds.yaml ~/.config/openstack/
        sudo chown -R $(id -u):$(id -g) ~/.config/openstack
    fi

    # Create test flavor
    if ! openstack --os-cloud default flavor show ${lab_prefix}-test 2>/dev/null; then
        openstack --os-cloud default flavor create ${lab_prefix}-test \
            --public \
            --ram 2048 \
            --disk 10 \
            --vcpus 2
    fi

    # Create flat provider network
    if ! openstack --os-cloud default network show flat 2>/dev/null; then
        openstack --os-cloud default network create \
            --share \
            --availability-zone-hint az1 \
            --external \
            --provider-network-type flat \
            --provider-physical-network physnet1 \
            flat
    fi

    # Create flat subnet
    if ! openstack --os-cloud default subnet show flat_subnet 2>/dev/null; then
        openstack --os-cloud default subnet create \
            --subnet-range 192.168.102.0/24 \
            --gateway 192.168.102.1 \
            --dns-nameserver 1.1.1.1 \
            --allocation-pool start=192.168.102.100,end=192.168.102.109 \
            --dhcp \
            --network flat \
            flat_subnet
    fi
}

function installK9s() {
    # Install k9s locally
    echo "Installing k9s..."
    if [ ! -e "/usr/bin/k9s" ]; then
        sudo wget -q https://github.com/derailed/k9s/releases/latest/download/k9s_linux_amd64.deb -O /tmp/k9s_linux_amd64.deb
        sudo apt install -y /tmp/k9s_linux_amd64.deb
        sudo rm /tmp/k9s_linux_amd64.deb
    fi
}

function runGenestackSetup() {
    # Run Genestack infrastructure and OpenStack setup locally
    # Usage: runGenestackSetup <gateway_domain> <acme_email>

    local gateway_domain="$1"
    local acme_email="$2"
    local disable_openstack="${3:-false}"

    echo "Installing OpenStack Infrastructure"
    sudo LONGHORN_STORAGE_REPLICAS=1 \
         GATEWAY_DOMAIN="${gateway_domain}" \
         ACME_EMAIL="${acme_email}" \
         HYPERCONVERGED=true \
         ENVOY_GATEWAY_CONFIG_FILE="${ENVOY_GATEWAY_CONFIG_FILE:-}" \
         /opt/genestack/bin/setup-infrastructure.sh

    if [ ${disable_openstack} = false ]; then
      echo "Installing OpenStack"
      sudo /opt/genestack/bin/setup-openstack.sh
      sudo /opt/genestack/bin/setup-openstack-rc.sh
    fi
}

#############################################################################
# Remote Configuration Functions (for SSH-based setup on jump hosts)
#############################################################################

function configureGenestackRemote() {
    # Configure Genestack on a remote jump host via SSH
    # Usage: configureGenestackRemote <ssh_user> <jump_host_ip> <metal_lb_ip> <gateway_domain>
    #
    # This function SSHes to the jump host and writes all the service helm overrides
    # and endpoints configuration. It's used by both Kubespray and Talos scripts.

    local ssh_user="$1"
    local jump_host="$2"
    local metal_lb_ip="$3"
    local gateway_domain="$4"
    local internal_metal_lb_ip="${METAL_LB_INTERNAL_IP:-}"
    local os_config="$(cat ${SCRIPT_DIR}/../../openstack-components.yaml)"

    echo "Configuring Genestack service overrides on jump host..."

    {
        declare -f writeMetalLBConfig
        declare -f writeEnvoyGatewayConfig
        declare -f writeServiceHelmOverrides
        declare -f writeEndpointsConfig
        declare -f writeOpenstackComponentsConfig
        declare -f detectPlatform
        declare -f ensureTool
        declare -f ensureYq
        declare -f installYq

        cat <<EOF
export HYPERCONVERGED_CINDER_VOLUME=$CINDER_VOLUME_ENABLED
export HYPERCONVERGED_TELEMETRY_SETUP=$HYPERCONVERGED_TELEMETRY_SETUP
# writeServiceHelmOverrides (shipped above via declare -f and executed on the
# jump host) selects the cinder/nova/barbican override variants by testing
# CINDER_VOLUME_ENABLED, which only exists on the workstation - export the
# resolved value into the remote session too.
export CINDER_VOLUME_ENABLED=$CINDER_VOLUME_ENABLED
export MANILA_SHARE_ENABLED=$MANILA_SHARE_ENABLED
export HYPERCONVERGED_ENVOY_GATEWAY_CONFIG=${HYPERCONVERGED_ENVOY_GATEWAY_CONFIG:-false}
export HYPERCONVERGED_ENVOY_GATEWAY_ACME=${HYPERCONVERGED_ENVOY_GATEWAY_ACME:-false}
export METAL_LB_INTERNAL_IP='${internal_metal_lb_ip}'
export ACME_EMAIL='${ACME_EMAIL:-}'
export INCLUDE_LIST=("${INCLUDE_LIST[@]}")
export EXCLUDE_LIST=("${EXCLUDE_LIST[@]}")
set -e
detectPlatform
ensureYq
writeMetalLBConfig '${metal_lb_ip}' '/etc/genestack/manifests/metallb/metallb-openstack-service-lb.yml' '${internal_metal_lb_ip}'
if [ "\${HYPERCONVERGED_ENVOY_GATEWAY_CONFIG:-false}" = "true" ]; then
    writeEnvoyGatewayConfig '${gateway_domain}' '/etc/genestack/envoy-gateways.yaml'
fi
writeServiceHelmOverrides '/etc/genestack/helm-configs'
writeEndpointsConfig '${gateway_domain}' '/etc/genestack/helm-configs/global_overrides/endpoints.yaml'
writeOpenstackComponentsConfig '/etc/genestack/openstack-components.yaml' "${os_config}"
echo 'Genestack service configuration complete'
EOF
    } | _ssh bash
}

function runGenestackSetupRemote() {
    # Run Genestack infrastructure and OpenStack setup on a remote jump host
    # Usage: runGenestackSetupRemote <ssh_user> <jump_host_ip> <gateway_domain> <acme_email>

    local ssh_user="$1"
    local jump_host="$2"
    local gateway_domain="$3"
    local acme_email="$4"
    local disable_openstack="${5:-false}"

    echo "Installing OpenStack Infrastructure on jump host..."

    {
        declare -f runGenestackSetup
        declare -f detectPlatform
        declare -f ensureTool
        declare -f ensureYq
        declare -f installYq

        cat <<EOF
export HYPERCONVERGED_ENVOY_GATEWAY_CONFIG=${HYPERCONVERGED_ENVOY_GATEWAY_CONFIG:-false}
export HYPERCONVERGED_ENVOY_GATEWAY_ACME=${HYPERCONVERGED_ENVOY_GATEWAY_ACME:-false}
set -e
detectPlatform
ensureYq
if [ "\${HYPERCONVERGED_ENVOY_GATEWAY_CONFIG:-false}" = "true" ]; then
    export ENVOY_GATEWAY_CONFIG_FILE=/etc/genestack/envoy-gateways.yaml
fi
runGenestackSetup "${gateway_domain}" "${acme_email}" ${disable_openstack}

EOF
    } | _ssh bash
}

function waitForOpenStackAPIsReady() {
    # Wait for Nova and Neutron APIs to be ready
    # Usage: waitForOpenStackAPIsReady [timeout_seconds]
    #
    # This function waits for the Nova and Neutron API services to become
    # available and responsive before proceeding with post-setup tasks.

    local timeout="${1:-300}"
    local interval=10
    local elapsed=0

    echo "Waiting for OpenStack APIs to be ready (timeout: ${timeout}s)..."

    if command -v openstack >/dev/null 2>&1; then
        echo "OpenStack CLI found"
    else
        echo "Sourcing OpenStack RC file..."
        source /opt/genestack/scripts/genestack.rc
    fi

    echo "Running Generic Genestack post setup..."

    mkdir -p ~/.config/openstack
    if [ ! -f ~/.config/openstack/clouds.yaml ] && sudo test -f /root/.config/openstack/clouds.yaml; then
        sudo cp /root/.config/openstack/clouds.yaml ~/.config/openstack/
        sudo chown -R $(id -u):$(id -g) ~/.config/openstack
    fi

    # Wait for Keystone (authentication) to be ready first
    echo "  Checking Keystone authentication..."
    while [[ $elapsed -lt $timeout ]]; do
        if openstack --os-cloud default token issue >/dev/null 2>&1; then
            echo "  Keystone is ready"
            break
        fi
        echo "  Keystone not ready yet, waiting ${interval}s... (${elapsed}s/${timeout}s)"
        sleep $interval
        ((elapsed+=interval))
    done

    if [[ $elapsed -ge $timeout ]]; then
        echo "ERROR: Timeout waiting for Keystone API"
        return 1
    fi

    # Wait for Nova API to be ready
    echo "  Checking Nova API..."
    elapsed=0
    while [[ $elapsed -lt $timeout ]]; do
        if openstack --os-cloud default compute service list >/dev/null 2>&1; then
            # Verify at least one compute service is up
            local nova_up=$(openstack --os-cloud default compute service list -f value -c State 2>/dev/null | grep -c "up" || echo "0")
            if [[ $nova_up -gt 0 ]]; then
                echo "  Nova API is ready (${nova_up} service(s) up)"
                break
            fi
        fi
        echo "  Nova API not ready yet, waiting ${interval}s... (${elapsed}s/${timeout}s)"
        sleep $interval
        ((elapsed+=interval))
    done

    if [[ $elapsed -ge $timeout ]]; then
        echo "ERROR: Timeout waiting for Nova API"
        return 1
    fi

    # Wait for Neutron API to be ready
    # NOTE: Do not gate on "network agent alive=true" because OVN-based
    # deployments may not report classic Neutron agents in that format.
    echo "  Checking Neutron API..."
    elapsed=0
    while [[ $elapsed -lt $timeout ]]; do
        # Primary readiness signal: Neutron API can answer list queries.
        if openstack --os-cloud default network list -f value -c ID >/dev/null 2>&1; then
            # Optional telemetry: try to print agent count when available.
            local neutron_agents
            neutron_agents=$(openstack --os-cloud default network agent list -f value -c Alive 2>/dev/null | wc -l || echo "0")
            echo "  Neutron API is ready (${neutron_agents} agent row(s) reported)"
            break
        fi
        echo "  Neutron API not ready yet, waiting ${interval}s... (${elapsed}s/${timeout}s)"
        sleep $interval
        ((elapsed+=interval))
    done

    if [[ $elapsed -ge $timeout ]]; then
        echo "ERROR: Timeout waiting for Neutron API"
        return 1
    fi

    echo "OpenStack APIs are ready"
    return 0
}

function waitForOpenStackAPIsReadyRemote() {
    # Wait for Nova and Neutron APIs on a remote jump host
    # Usage: waitForOpenStackAPIsReadyRemote <ssh_user> <jump_host_ip> [timeout_seconds]

    local ssh_user="$1"
    local jump_host="$2"
    local timeout="${3:-300}"

    echo "Waiting for OpenStack APIs on jump host..."

    {
        declare -f waitForOpenStackAPIsReady

        cat <<EOF
set -e
waitForOpenStackAPIsReady "${timeout}"
EOF
    } | _ssh bash
}

function createPostSetupResourcesRemote() {
    # Run post-setup configuration on a remote jump host
    # Usage: createPostSetupResourcesRemote <ssh_user> <jump_host_ip> <lab_name_prefix>

    local ssh_user="$1"
    local jump_host="$2"
    local lab_prefix="$3"

    echo "Running post-setup configuration on jump host..."

    {
        declare -f createPostSetupResources
        declare -f detectPlatform
        declare -f ensureTool
        declare -f ensureYq
        declare -f installYq

        cat <<EOF
set -e
detectPlatform
ensureYq
createPostSetupResources "${lab_prefix}"
EOF

    } | _ssh bash
}

function installK9sRemote() {
    # Install k9s on a remote jump host
    # Usage: installK9sRemote <ssh_user> <jump_host_ip>

    local ssh_user="$1"
    local jump_host="$2"

    echo "Installing k9s on jump host..."

    {
        declare -f installK9s

        cat <<EOF
set -e
installK9s
EOF
    } | _ssh bash
}

function cloneGenestackOnJumpHost() {
    # Clone the Genestack repository on the jump host
    # Usage: cloneGenestackOnJumpHost
    _ssh <<'EOC'
    set -e
    if [ ! -d "/opt/genestack" ]; then
        sudo git clone --recurse-submodules -j4 https://github.com/rackerlabs/genestack /opt/genestack
    fi
    echo "Updating Genestack repository on jump host and initializing submodules..."
    sudo git config --global --add safe.directory /opt/genestack
    pushd /opt/genestack
        sudo git submodule update --init --recursive
    popd
EOC
}

function cinderVolumeSetup() {
    local net_name="${LAB_NAME_PREFIX}-net"

    echo "Running cinder volume setup..."

    # capture IPs (not VIP) for each server
    IP_0=$(openstack server show ${LAB_NAME_PREFIX}-0 -f json | jq -r '.addresses' | jq --arg net_name "${net_name}" -r '.[$net_name][0]')
    IP_1=$(openstack server show ${LAB_NAME_PREFIX}-1 -f json | jq -r '.addresses' | jq --arg net_name "${net_name}" -r '.[$net_name][0]')
    IP_2=$(openstack server show ${LAB_NAME_PREFIX}-2 -f json | jq -r '.addresses' | jq --arg net_name "${net_name}" -r '.[$net_name][0]')
    JUMP_HOST_IP=$(openstack server show ${LAB_NAME_PREFIX}-0 -f json | jq -r '.addresses' | jq --arg net_name "${net_name}" -r '.[$net_name][1]')

    # VM specific setup
    echo "[VM] Updating ~/.ssh/config"
    cat >> ~/.ssh/config << SSH_CONFIG_EOF
Host *
    User ubuntu
    ForwardAgent yes
    ForwardX11Trusted yes
    AddKeysToAgent yes
    IdentityFile /home/ubuntu/.ssh/${LAB_NAME_PREFIX}-key.pem
    ProxyCommand none
    TCPKeepAlive yes
    ServerAliveInterval 300
    Ciphers aes128-ctr,aes192-ctr,aes256-ctr,aes128-cbc,3des-cbc
    MACs hmac-sha2-512,hmac-sha2-256,hmac-md5,hmac-sha1,umac-64@openssh.com
    KexAlgorithms +diffie-hellman-group1-sha1
SSH_CONFIG_EOF

    echo "[VM] Removing ~/.ssh/known_hosts"
    rm -f ~/.ssh/known_hosts

    # Jump Host setup
    PEM_CONTENT=$(cat ~/.ssh/${LAB_NAME_PREFIX}-key.pem)
    PUB_CONTENT=$(cat ~/.ssh/${LAB_NAME_PREFIX}-key.pub)

    {
        cat << JUMP_HOST_EOF
source /opt/genestack/scripts/genestack.rc

echo "[JUMP_HOST] Setup for admin operations"
mkdir -p ~/.config/openstack
if [ ! -f ~/.config/openstack/clouds.yaml ] && sudo test -f /root/.config/openstack/clouds.yaml; then
    # Note: escaped \$(id ...) so expansion happens on the jump host.
    sudo cp /root/.config/openstack/clouds.yaml ~/.config/openstack/
    sudo chown -R "\$(id -u):\$(id -g)" ~/.config/openstack
fi

echo "[JUMP_HOST] Updating ~/.ssh/config"
cat >> ~/.ssh/config << SSH_CONFIG_EOF
Host *
    User ubuntu
    ForwardAgent yes
    ForwardX11Trusted yes
    AddKeysToAgent yes
    IdentityFile /home/ubuntu/.ssh/${LAB_NAME_PREFIX}-key.pem
    ProxyCommand none
    TCPKeepAlive yes
    ServerAliveInterval 300
    Ciphers aes128-ctr,aes192-ctr,aes256-ctr,aes128-cbc,3des-cbc
    MACs hmac-sha2-512,hmac-sha2-256,hmac-md5,hmac-sha1,umac-64@openssh.com
    KexAlgorithms +diffie-hellman-group1-sha1
SSH_CONFIG_EOF

echo "[JUMP_HOST] Creating ssh key"
echo "${PEM_CONTENT}" >> ~/.ssh/${LAB_NAME_PREFIX}-key.pem
echo "${PUB_CONTENT}" >> ~/.ssh/${LAB_NAME_PREFIX}-key.pub
chmod 600 ~/.ssh/${LAB_NAME_PREFIX}-key.pem
chmod 644 ~/.ssh/${LAB_NAME_PREFIX}-key.pub

echo "[JUMP_HOST] Updating /etc/hosts"
sudo sh -c 'cat >> /etc/hosts' << ETC_HOSTS_EOF
${IP_0} ${LAB_NAME_PREFIX}-0.cluster.local ${LAB_NAME_PREFIX}-0
${IP_1} ${LAB_NAME_PREFIX}-1.cluster.local ${LAB_NAME_PREFIX}-1
${IP_2} ${LAB_NAME_PREFIX}-2.cluster.local ${LAB_NAME_PREFIX}-2
ETC_HOSTS_EOF

echo "[JUMP_HOST] Creating PV/VG"
sudo pvcreate /dev/vdd
sudo vgcreate cinder-volumes-1 /dev/vdd
JUMP_HOST_EOF
    } | _ssh bash

    # Secondary Kube node setup
    {
        cat << NODE_1_EOF
echo "[Node 1] Creating PV/VG"
ssh -o ForwardAgent=yes -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -t ubuntu@${LAB_NAME_PREFIX}-1 "sudo pvcreate /dev/vdd && sudo vgcreate cinder-volumes-1 /dev/vdd"
NODE_1_EOF
    } | _ssh bash
    {
        cat << NODE_2_EOF
echo "[Node 2] Creating PV/VG"
ssh -o ForwardAgent=yes -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -t ubuntu@${LAB_NAME_PREFIX}-2 "sudo pvcreate /dev/vdd && sudo vgcreate cinder-volumes-1 /dev/vdd"
NODE_2_EOF
    } | _ssh bash

    # Ansible playbook time
    {
        cat << ANSIBLE_EOF
set -e
source /opt/genestack/scripts/genestack.rc

echo "[JUMP_HOST] Running cinder install script"
sudo /opt/genestack/bin/install.sh --service cinder

# Single run: the cinder_volumes role now waits for apt/dpkg locks and uses
# run_once for the delegated python3-kubernetes install, which eliminated the
# dpkg lock race that previously required running this playbook twice.
echo "[JUMP_HOST] Running cinder volumes playbook"
# Derive the cinder release branch from the chart version actually being
# installed on the control plane (/etc/genestack/helm-chart-versions.yaml is
# what install.sh --service cinder deploys from), e.g. 2026.1.9+abc -> stable/2026.1.
CINDER_RELEASE_BRANCH="stable/\$(yq '.charts.cinder' /etc/genestack/helm-chart-versions.yaml | cut -d. -f1,2)"
if [ "\${CINDER_RELEASE_BRANCH}" = "stable/" ] || [ "\${CINDER_RELEASE_BRANCH}" = "stable/null" ]; then
    echo "ERROR: could not derive cinder release branch from /etc/genestack/helm-chart-versions.yaml" >&2
    exit 1
fi
echo "[JUMP_HOST] cinder release branch: \${CINDER_RELEASE_BRANCH}"
# The storage interface and backend knobs expand on the workstation so they
# can be overridden via the environment without editing this script.
ansible-playbook -i /etc/genestack/inventory/inventory.yaml \
    -e "storage_network_interface=${CINDER_STORAGE_INTERFACE:-ansible_enp3s0} storage_network_interface_secondary=${CINDER_STORAGE_INTERFACE_SECONDARY:-${CINDER_STORAGE_INTERFACE:-ansible_enp3s0}} cinder_backend_name=${CINDER_BACKEND_NAME:-lvmdriver-1} cinder_worker_name=${CINDER_WORKER_NAME:-lvm} cinder_release_branch='\${CINDER_RELEASE_BRANCH}'" \
    /opt/genestack/ansible/playbooks/deploy-cinder-volume.yaml -f3

echo "[JUMP_HOST] Creating volume type and qos"
openstack volume type create \
    --description 'Standard with LUKS encryption' \
    --encryption-provider luks \
    --encryption-cipher aes-xts-plain64 \
    --encryption-key-size 256 \
    --encryption-control-location front-end \
    --property volume_backend_name=LVM_iSCSI \
    --property provisioning:max_vol_size='199' \
    --property provisioning:min_vol_size='1' \
    Standard
openstack volume qos create \
    --property read_iops_sec_per_gb='20' \
    --property write_iops_sec_per_gb='20' \
    Standard-Block
openstack volume qos associate Standard-Block Standard
openstack volume type set --private __DEFAULT__
ANSIBLE_EOF
    } | _ssh bash
}

function telemetrySetup() {
    # Install/configure the prerequisites the lab needs for telemetry.
    # Usage: telemetrySetup <rook_ceph_loop_dev_size_gib>
    #
    # <rook_ceph_loop_dev_size_gib> = 0 (the default) skips the whole function.
    # A positive value runs every step below, with an N GiB loop device per
    # node for Rook-Ceph.
    #
    # Steps:
    #   1. Redis, in dependency order, each followed by a wait:
    #      - install-redis-operator.sh    -> deployment/redis-operator
    #      - install-redis-replication.sh -> statefulset/redis-replication
    #      - install-redis-sentinel.sh    -> statefulset/redis-sentinel-sentinel
    #      (all in the redis-systems namespace)
    #   2. Postgres:
    #      - install-postgres-operator.sh -> deployment/postgres-operator
    #        (postgres-system), then the postgresqls.acid.zalan.do CRD
    #      - postgresql/postgres-cluster (openstack) -> status Running
    #   3. Rook-Ceph, then the services that depend on it:
    #      - Creates /dev/loop500 on every lab node, backed by a sparse file at
    #        /var/lib/ceph-loop/loop500.img and re-attached at boot by
    #        ceph-loop500.service (losetup alone does not survive a reboot,
    #        which would take the OSDs with it).
    #      - Writes and applies the rook-operator overlay (base + a generated
    #        patch allowing loop devices, token automount re-enabled on the
    #        rook-ceph-default/osd/rgw ServiceAccounts, image pinned to
    #        rook/ceph:v1.16.5) and waits for its rollout.
    #      - Labels ${LAB_NAME_PREFIX}-{0,1,2}.${GATEWAY_DOMAIN} with
    #        role=storage-node.
    #      - Writes and applies the rook-cluster overlay (base + one generated
    #        patch: useAllNodes/useAllDevices false and the lab node list, OSDs
    #        on loop500 only) and waits up to 20m for cephcluster/rook-ceph
    #        to reach phase Ready, failing fast with the prepare pod's logs
    #        if an OSD prepare pod crash-loops or its job fails.
    #      - Creates the openstack/ceph-etc ConfigMap with mon_host set to the
    #        running (non-canary) rook-ceph mon pod IPs (port 6789) and
    #        prints its ceph.conf. Fails if no mons are found.
    #      - Installs Gnocchi, then Ceilometer, each with
    #        helm --wait --wait-for-jobs --timeout 30m.
    #      - pip installs python-ceilometerclient and gnocchiclient into the
    #        jump host's ~/.venvs/genestack venv.
    #      The base variants are never applied, so the operator never runs
    #      rook/ceph:master and OSDs are never created on other disks.
    #
    # Requires: _ssh, LAB_NAME_PREFIX, GATEWAY_DOMAIN. Must run after the full
    # Genestack setup (runGenestackSetupRemote): Redis and Postgres need the
    # infrastructure's node labels (node-role.kubernetes.io/worker), the
    # openstack namespace and the default (Longhorn) StorageClass for their
    # PVCs, and Gnocchi needs Keystone from setup-openstack.sh. The kubespray
    # lab calls it after deployTrove.

    local rook_ceph_loop_dev_size="${1:-0}"

    if ! [[ "${rook_ceph_loop_dev_size}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: telemetrySetup: rook-ceph loop size must be 0 or a positive whole number of GiB (got '${rook_ceph_loop_size}')" >&2
        return 1
    fi
    rook_ceph_loop_dev_size=$((10#${rook_ceph_loop_dev_size}))

    # Gate for the whole function: 0 (the default) means telemetry is not
    # wanted, and Gnocchi/Ceilometer need Rook-Ceph anyway.
    if [ "${rook_ceph_loop_dev_size}" -eq 0 ]; then
        echo "Skipping telemetry setup: Rook-Ceph loop device size is 0"
        return 0
    fi

    echo "Running telemetry setup..."

    #########################################################################
    # Redis: operator, replication cluster, sentinel
    #
    # Order matters: sentinel requires the operator and replication cluster
    # (see docs/infrastructure-redis.md). The replication and sentinel
    # StatefulSets are created asynchronously by the operator after helm
    # returns, so wait for each to exist before waiting on its rollout.
    #########################################################################
    echo "Installing Redis (operator, replication, sentinel)..."
    _ssh <<'EOC'
set -e

function waitForStatefulSet() {
    # Usage: waitForStatefulSet <namespace> <name> [timeout_seconds]
    local ns="$1"
    local name="$2"
    local timeout="${3:-300}"
    local waited=0

    echo "Waiting for statefulset ${ns}/${name} to be created"
    until kubectl -n "${ns}" get statefulset "${name}" >/dev/null 2>&1; do
        if [ "${waited}" -ge "${timeout}" ]; then
            echo "ERROR: statefulset ${ns}/${name} was not created within ${timeout}s" >&2
            kubectl -n "${ns}" get pods -o wide || true
            return 1
        fi
        sleep 5
        waited=$((waited + 5))
    done

    echo "Waiting for statefulset ${ns}/${name} to be ready"
    kubectl -n "${ns}" rollout status "statefulset/${name}" --timeout="${timeout}s"
}

sudo /opt/genestack/bin/install-redis-operator.sh
echo "Waiting for the redis-operator to be available"
kubectl -n redis-systems wait --timeout=5m deployments.apps/redis-operator --for=condition=available

sudo /opt/genestack/bin/install-redis-replication.sh
waitForStatefulSet redis-systems redis-replication 300

sudo /opt/genestack/bin/install-redis-sentinel.sh
waitForStatefulSet redis-systems redis-sentinel-sentinel 300
EOC

    #########################################################################
    # Postgres: zalando operator + postgres-cluster
    #
    # The operator registers the postgresqls.acid.zalan.do CRD itself after it
    # starts, so wait for the CRD to exist and be established before applying
    # the cluster CR, then wait for the operator to report it Running.
    #########################################################################
    echo "Installing Postgres (operator, postgres-cluster)..."
    _ssh <<'EOC'
set -e

sudo /opt/genestack/bin/install-postgres-operator.sh
echo "Waiting for the postgres-operator to be available"
kubectl -n postgres-system wait --timeout=5m deployments.apps/postgres-operator --for=condition=available

echo "Waiting for the postgresqls.acid.zalan.do CRD to be created"
waited=0
until kubectl get crd postgresqls.acid.zalan.do >/dev/null 2>&1; do
    if [ "${waited}" -ge 300 ]; then
        echo "ERROR: CRD postgresqls.acid.zalan.do was not created within 300s" >&2
        kubectl -n postgres-system get pods -o wide || true
        exit 1
    fi
    sleep 5
    waited=$((waited + 5))
done
kubectl wait --timeout=2m crd/postgresqls.acid.zalan.do --for=condition=established

kubectl apply -f - <<EOF
apiVersion: "acid.zalan.do/v1"
kind: postgresql
metadata:
  name: postgres-cluster
  namespace: openstack
spec:
  dockerImage: ghcr.io/zalando/spilo-16:3.2-p3
  teamId: "acid"
  numberOfInstances: 3
  postgresql:
    version: "16"
    parameters:
      log_autovacuum_min_duration: "1000"
      log_connections: "off"
      log_destination: csvlog
      log_directory: ../pg_log
      log_disconnections: "off"
      log_filename: postgresql-%u.log
      log_min_duration_statement: "500"
      log_rotation_age: "1440"
      log_rotation_size: "0"
      log_statement: none
      log_temp_files: "10240"
      log_truncate_on_rotation: "on"
      # Lab sizing: 4096 would OOM the 1Gi pods well before being reached.
      max_connections: "500"
      # Lab sizing: ~25% of the pod memory limit below. The lab nodes are
      # 16-24GB and also run the OpenStack control plane, so 8GB per
      # instance (x3) does not fit; it would also exceed the operator's
      # small default memory limit and the pods would OOM/fail to start.
      shared_buffers: "256MB"
  # Explicit resources so the operator's small defaults don't apply.
  resources:
    requests:
      cpu: 100m
      memory: 512Mi
    limits:
      cpu: "1"
      memory: 1Gi
  # Lab sizing: 3 instances x 10Gi of Longhorn storage on ~100GB nodes.
  volume:
    size: 10Gi
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
          - key: node-role.kubernetes.io/worker
            operator: In
            values:
            - worker
EOF

echo "Waiting for postgresql/postgres-cluster to be Running"
kubectl -n openstack wait --timeout=15m postgresql/postgres-cluster \
    --for=jsonpath='{.status.PostgresClusterStatus}'=Running
EOC

    #########################################################################
    # Rook-Ceph
    #########################################################################
    echo "Creating /dev/loop500 on each lab node (size: ${rook_ceph_loop_dev_size}G)..."
    {
        # Only these two values are expanded locally; everything below the
        # quoted 'EOLOOP' delimiter is sent to the jump host verbatim.
        echo "LAB_NAME_PREFIX='${LAB_NAME_PREFIX}'"
        echo "ROOK_LOOP_DEV_SIZE='${rook_ceph_loop_dev_size}G'"
        cat <<'EOLOOP'
set -e
cat > /tmp/install-loop500.sh <<'EOINSTALL'
#!/usr/bin/env bash
# Usage: install-loop500.sh <size>   (run as root on a lab node)
set -euo pipefail
LOOP_DEV_SIZE="${1:-20G}"

cat > /usr/local/sbin/setup-loop500.sh <<'EOSETUP'
#!/usr/bin/env bash
# Attach /dev/loop500 to its backing file (idempotent).
set -euo pipefail
LOOP_DEV_SIZE="${1:-20G}"
LOOP_DIR=/var/lib/ceph-loop
LOOP_FILE="${LOOP_DIR}/loop500.img"
LOOP_DEV=/dev/loop500

modprobe loop
mkdir -p "${LOOP_DIR}"
# Sparse file: only consumes disk as Ceph writes to it.
[ -f "${LOOP_FILE}" ] || truncate -s "${LOOP_DEV_SIZE}" "${LOOP_FILE}"
if [ ! -b "${LOOP_DEV}" ]; then
    mknod -m 0660 "${LOOP_DEV}" b 7 500
    chown root:disk "${LOOP_DEV}"
fi
# losetup <dev> exits non-zero when the device is not attached.
if ! losetup "${LOOP_DEV}" >/dev/null 2>&1; then
    losetup "${LOOP_DEV}" "${LOOP_FILE}"
fi
losetup "${LOOP_DEV}"
EOSETUP
chmod 0755 /usr/local/sbin/setup-loop500.sh

cat > /etc/systemd/system/ceph-loop500.service <<EOUNIT
[Unit]
Description=Attach /dev/loop500 for the Rook-Ceph lab OSD
DefaultDependencies=no
After=local-fs.target
Before=kubelet.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/setup-loop500.sh ${LOOP_DEV_SIZE}

[Install]
WantedBy=multi-user.target
EOUNIT

systemctl daemon-reload
systemctl enable --now ceph-loop500.service
EOINSTALL

# -0 is the jump host itself; -1 and -2 are reached over SSH from here.
echo "  ${LAB_NAME_PREFIX}-0: creating /dev/loop500"
sudo bash /tmp/install-loop500.sh "${ROOK_LOOP_SIZE}"
for node in ${LAB_NAME_PREFIX}-1 ${LAB_NAME_PREFIX}-2; do
    echo "  ${node}: creating /dev/loop500"
    ssh -o StrictHostKeyChecking=no "${node}" "sudo bash -s -- '${ROOK_LOOP_SIZE}'" < /tmp/install-loop500.sh
done
rm -f /tmp/install-loop500.sh
EOLOOP
    } | _ssh bash

    echo "Deploying Rook-Ceph with hyperconverged lab patches..."
    _ssh <<EOC
set -e
ROOK_OPERATOR_OVERLAY=/etc/genestack/kustomize/rook-operator/overlay
ROOK_CLUSTER_OVERLAY=/etc/genestack/kustomize/rook-cluster/overlay
mkdir -p \${ROOK_OPERATOR_OVERLAY} \${ROOK_CLUSTER_OVERLAY}

# Operator overlay: base + a patch allowing loop devices (Rook refuses to
# use them otherwise), token automount re-enabled on the Rook
# ServiceAccounts, and the image pinned to rook/ceph:v1.16.5 instead of
# the base's floating rook/ceph:master (matches
# docs/storage-ceph-rook-internal.md).
cat > \${ROOK_OPERATOR_OVERLAY}/rook-operator-hyperconverged-patch.yaml <<EOF
---
kind: ConfigMap
apiVersion: v1
metadata:
  name: rook-ceph-operator-config
  namespace: rook-ceph
data:
  ROOK_CEPH_ALLOW_LOOP_DEVICES: "true"
EOF

cat > \${ROOK_OPERATOR_OVERLAY}/kustomization.yaml <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../base
patches:
  - path: rook-operator-hyperconverged-patch.yaml
    target:
      kind: ConfigMap
      name: rook-ceph-operator-config
  # The base common.yaml disables token automount on these ServiceAccounts
  # (genestack PR #1746), but OSD prepare pods run as rook-ceph-osd and call
  # the Kubernetes API, so without this they crash with "failed to get k8s
  # cluster config: open
  # /var/run/secrets/kubernetes.io/serviceaccount/token".
  - target:
      kind: ServiceAccount
      name: "rook-ceph-(default|osd|rgw)"
    patch: |-
      - op: replace
        path: /automountServiceAccountToken
        value: true
images:
  - name: rook/ceph
    newTag: v1.16.5
EOF

# Cluster overlay: base + a patch so only the listed nodes and their loop500
# device are used, never every node/device (the base sets
# useAllNodes/useAllDevices). Generated here because the node names depend
# on LAB_NAME_PREFIX/GATEWAY_DOMAIN, and kustomize has no variable
# substitution.
cat > \${ROOK_CLUSTER_OVERLAY}/rook-cluster-hyperconverged-patch.yaml <<EOF
---
apiVersion: ceph.rook.io/v1
kind: CephCluster
metadata:
  name: rook-ceph
  namespace: rook-ceph
spec:
  storage:
    useAllNodes: false
    useAllDevices: false
    nodes:
      - name: "${LAB_NAME_PREFIX}-0.${GATEWAY_DOMAIN}"
        devices:
          - name: "loop500"
      - name: "${LAB_NAME_PREFIX}-1.${GATEWAY_DOMAIN}"
        devices:
          - name: "loop500"
      - name: "${LAB_NAME_PREFIX}-2.${GATEWAY_DOMAIN}"
        devices:
          - name: "loop500"
EOF

cat > \${ROOK_CLUSTER_OVERLAY}/kustomization.yaml <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../base
patches:
  - path: rook-cluster-hyperconverged-patch.yaml
    target:
      kind: CephCluster
      name: rook-ceph
EOF

kubectl apply -k \${ROOK_OPERATOR_OVERLAY}
echo "Waiting for the rook-ceph-operator rollout to complete"
kubectl -n rook-ceph rollout status deploy/rook-ceph-operator --timeout=5m

kubectl label node --overwrite ${LAB_NAME_PREFIX}-0.${GATEWAY_DOMAIN} role=storage-node
kubectl label node --overwrite ${LAB_NAME_PREFIX}-1.${GATEWAY_DOMAIN} role=storage-node
kubectl label node --overwrite ${LAB_NAME_PREFIX}-2.${GATEWAY_DOMAIN} role=storage-node

# Cluster: overlay = base + generated lab storage patch (loop500 only).
kubectl apply -k \${ROOK_CLUSTER_OVERLAY}
EOC

    # Wait for cephcluster/rook-ceph to be Ready, failing fast instead of
    # waiting out the timeout when OSD prepare is broken. The operator does
    # not notice a failed prepare job; it just keeps "Configuring Ceph OSDs".
    echo "Waiting for cephcluster/rook-ceph to be Ready"
    _ssh <<'EOC'
set -e
timeout=1200
waited=0
while :; do
    phase=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [ "${phase}" = "Ready" ]; then
        echo "cephcluster/rook-ceph is Ready"
        break
    fi

    # A prepare pod crash-looping (restarts >= 2) or a prepare job marked
    # Failed means OSDs will never come up; show why and stop.
    bad_pod=$(kubectl -n rook-ceph get pods -l app=rook-ceph-osd-prepare \
        -o jsonpath='{range .items[*]}{.metadata.name} {.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null \
        | awk '$2 >= 2 {print $1; exit}')
    failed_job=$(kubectl -n rook-ceph get jobs -l app=rook-ceph-osd-prepare \
        -o jsonpath='{range .items[*]}{.metadata.name} {.status.failed}{"\n"}{end}' 2>/dev/null \
        | awk '$2 != "" && $2 > 0 {print $1; exit}')
    if [ -n "${bad_pod}" ] || [ -n "${failed_job}" ]; then
        echo "ERROR: Rook OSD prepare is failing (pod: ${bad_pod:-none}, job: ${failed_job:-none})" >&2
        if [ -n "${bad_pod}" ]; then
            kubectl -n rook-ceph get pod "${bad_pod}" \
                -o jsonpath='{range .status.containerStatuses[*]}{.name}: {.lastState.terminated.reason} {.lastState.terminated.message}{"\n"}{end}' >&2 || true
            kubectl -n rook-ceph logs "${bad_pod}" -c provision --previous --tail=40 >&2 || true
        fi
        if [ -n "${failed_job}" ]; then
            kubectl -n rook-ceph get job "${failed_job}" \
                -o jsonpath='{range .status.conditions[*]}{.type} {.reason}: {.message}{"\n"}{end}' >&2 || true
        fi
        exit 1
    fi

    if [ "${waited}" -ge "${timeout}" ]; then
        echo "ERROR: cephcluster/rook-ceph not Ready after ${timeout}s (phase: ${phase:-unknown})" >&2
        kubectl -n rook-ceph get cephcluster rook-ceph >&2 || true
        kubectl -n rook-ceph get pods -o wide >&2 || true
        exit 1
    fi
    sleep 10
    waited=$((waited + 10))
done
EOC

    # ceph-etc ConfigMap: points OpenStack clients at the Rook mons.
    # Quoted 'EOC' so the mon lookup runs on the jump host, not locally.
    echo "Creating the openstack/ceph-etc ConfigMap..."
    _ssh <<'EOC'
set -e
# Running mon pods only, selected by label (not grep) so Rook's
# rook-ceph-mon-*-canary pods (labelled mon_canary=true) are excluded.
MON_HOST=$(kubectl -n rook-ceph get pods \
    -l 'app=rook-ceph-mon,!mon_canary' \
    --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' \
    | sed '/^$/d; s/$/:6789/' | paste -sd, -)

if [ -z "${MON_HOST}" ]; then
    echo "ERROR: no running rook-ceph mon pods found; refusing to write ceph-etc with an empty mon_host" >&2
    kubectl -n rook-ceph get pods -l app=rook-ceph-mon -o wide || true
    exit 1
fi
echo "Ceph mon_host: ${MON_HOST}"

kubectl apply -n openstack -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ceph-etc
  namespace: openstack
data:
  ceph.conf: |
    [global]
    mon_host = ${MON_HOST}
EOF
kubectl get configmap -n openstack ceph-etc -o "jsonpath={.data['ceph\.conf']}"
echo
EOC

    # Gnocchi: needs everything above (redis-sentinel for incoming and
    # coordination, postgres-cluster, rook-ceph-admin-keyring, ceph-etc)
    # plus Keystone (installed earlier by setup-openstack.sh) for its
    # ks-user/ks-service/ks-endpoints jobs.
    #
    # Wait: install-gnocchi.sh forwards extra args to helm, so --wait
    # --wait-for-jobs blocks until all of the chart's Deployments,
    # DaemonSets and Jobs are ready/complete (the later --timeout
    # overrides the installer's default 120m).
    echo "Installing Gnocchi..."
    _ssh <<'EOC'
set -e
sudo /opt/genestack/bin/install-gnocchi.sh --wait --wait-for-jobs --timeout 30m
EOC

    # Ceilometer: publishes to Gnocchi, so it goes after the Gnocchi wait.
    # Same helm --wait --wait-for-jobs wait as Gnocchi.
    echo "Installing Ceilometer..."
    _ssh <<'EOC'
set -e
mkdir -p "/etc/genestack/helm-configs/ceilometer"
sudo /opt/genestack/bin/install-ceilometer.sh --wait --wait-for-jobs --timeout 30m

# There is a bug in ceilometer neutron code that results in only the public endpoint being used for
# any service, but an HCL requires internal endpoints be used, so patch the neutron code.
# Note: This is only a problem for an HCL since the ceilometer neutron code defaults to using
#       public endpoints which works every except in an HCL
# Note: This is done after ceilometer is installed and running so that the ceilometer-central pod
#       can be scraped to get the current neutron code that is in play to eliminate the need to keep
#       static copies in the genestack repo for every potential release. Unfortunately, this
#       requires a second install of ceilometer to get the updates in play
CEILOMETER_CENTRAL_POD=$(kubectl get pods -A | grep ceilometer-central | awk {'print $2'})
kubectl cp \
        "openstack/${CEILOMETER_CENTRAL_POD}":/var/lib/openstack/lib/python3.12/site-packages/ceilometer/neutron_client.py \
        /tmp/neutron_client.py -c ceilometer-central
sed -i "s/'endpoint_type': creds.interface/'interface': creds.interface/" /tmp/neutron_client.py
kubectl create configmap ceilometer-neutron-client-patch \
  --from-file=neutron_client.py=/tmp/neutron_client.py \
  -n openstack
cat > /etc/genestack/helm-configs/ceilometer/ceilometer-helm-overrides.yaml <<HELM_EOF
---
pod:
  mounts:
    ceilometer_central:
      ceilometer_central:
        volumeMounts:
          - name: neutron-client-patch
            mountPath: /var/lib/openstack/lib/python3.12/site-packages/ceilometer/neutron_client.py
            subPath: neutron_client.py
            readOnly: true
        volumes:
          - name: neutron-client-patch
            configMap:
              name: ceilometer-neutron-client-patch
    ceilometer_notification:
      ceilometer_notification:
        volumeMounts:
          - name: neutron-client-patch
            mountPath: /var/lib/openstack/lib/python3.12/site-packages/ceilometer/neutron_client.py
            subPath: neutron_client.py
            readOnly: true
        volumes:
          - name: neutron-client-patch
            configMap:
              name: ceilometer-neutron-client-patch
HELM_EOF
sudo /opt/genestack/bin/install-ceilometer.sh --wait --wait-for-jobs --timeout 30m
EOC

    # Ceilometer/Gnocchi CLI clients, installed into the jump host's
    # genestack venv (the one genestack.rc activates, alongside the
    # openstack CLI). Pinned to the latest releases on PyPI;
    # python-ceilometerclient is retired upstream (last release 2017).
    echo "Installing python-ceilometerclient and gnocchiclient..."
    _ssh <<'EOC'
set -e
~/.venvs/genestack/bin/pip install python-ceilometerclient==2.9.0 gnocchiclient==7.2.0
EOC

    echo "Telemetry setup complete"
}

function install_preconf_octavia() {
    echo "Installing Octavia preconf"
    _ssh << 'EOC'
set -e

source ~/.venvs/genestack/bin/activate

mkdir -p ~/.config/openstack
if [ ! -f ~/.config/openstack/clouds.yaml ] && sudo test -f /root/.config/openstack/clouds.yaml; then
    sudo cp /root/.config/openstack/clouds.yaml ~/.config/openstack/
    sudo chown -R "$(id -u):$(id -g)" ~/.config/openstack
fi

OCTAVIA_HELM_FILE=/tmp/octavia_helm_overrides.yaml

sudo ANSIBLE_SSH_PIPELINING=0 /root/.venvs/genestack/bin/ansible-playbook /opt/genestack/ansible/playbooks/octavia-preconf-main.yaml \
    -e octavia_os_password=$(sudo /usr/local/bin/kubectl get secrets keystone-admin -n openstack -o jsonpath='{.data.password}' | base64 -d) \
    -e octavia_os_region_name=$(sudo ~/.venvs/genestack/bin/openstack --os-cloud=default endpoint list --service keystone --interface internal -c Region -f value) \
    -e octavia_os_auth_url=$(sudo ~/.venvs/genestack/bin/openstack --os-cloud=default endpoint list --service keystone --interface internal -c URL -f value) \
    -e octavia_os_endpoint_type=internal \
    -e octavia_helm_file=$OCTAVIA_HELM_FILE \
    -e interface=internal \
    -e endpoint_type=internal

echo "Installing Octavia"
sudo /opt/genestack/bin/install.sh --service octavia -f $OCTAVIA_HELM_FILE
EOC
}

function deploySwift() {
    echo "Running standalone Swift deployment ..."

    local swift_region_name="${1:-RegionOne}"

    {
        cat << JUMP_HOST_EOF
# check if swift is to be installed, otherwise exit cleanly
if ! grep "swift: true" /etc/genestack/openstack-components.yaml &>/dev/null; then
    echo "Swift not enabled in openstack-components.yaml, skipping"
    exit 0
fi

set -e
source /opt/genestack/scripts/genestack.rc

local oslo_messaging_notifications_driver=noop
if [[ "${hyperconverged_telemetry_setup}" = "true" ]]; then
    oslo_messaging_notifications_driver=messagingv2

echo "Deploying Swift SAIO"
# add force_deploy_saio=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/deploy-swift.yaml \
    -e "swift_region_name=${swift_region_name} oslo_messaging_notifications_driver=${oslo_messaging_notifications_driver}"
JUMP_HOST_EOF
    } | _ssh bash
}

function deployManila() {
    # Run the Manila enablement flow on the jump host:
    #   secret prerequisites → image_build → pre_deploy → helm install → post_deploy
    # (tag sequence documented in ansible/roles/manila_enablement_techpreview)
    # The playbook is self-sufficient: it reads the keystone-admin password
    # from the K8s secret and authenticates via its own OS_* environment.
    echo "Running manila deployment ..."

    # The caller gates this on MANILA_SHARE_ENABLED. deployManila performs the
    # single manila install itself (install.sh --service manila after pre_deploy), so
    # manila is intentionally NOT in the openstack batch - do not re-add a
    # components.yaml gate here or it will exit without installing.
    _ssh << 'EOC'
set -e
# activate environment for openstack commands
source /opt/genestack/scripts/genestack.rc

echo "Running playbook for Manila secret prerequisites"
ansible-playbook /opt/genestack/ansible/playbooks/manila-enablement-techpreview.yaml \
    --tags secrets

echo "Running playbook for manila image_build"
ansible-playbook /opt/genestack/ansible/playbooks/manila-enablement-techpreview.yaml \
    --tags image_build

echo "Running playbook for manila pre_deploy"
ansible-playbook /opt/genestack/ansible/playbooks/manila-enablement-techpreview.yaml \
    --tags pre_deploy

echo "Installing Manila via Helm chart"
sudo /opt/genestack/bin/install.sh --service manila

echo "Running playbook for manila post_deploy"
ansible-playbook /opt/genestack/ansible/playbooks/manila-enablement-techpreview.yaml \
    --tags post_deploy
EOC
}

function deployTrove() {
    echo "Running Trove deployment ..."

    local trove_region_name="${1:-RegionOne}"
    local public_provider_net_name="${2:-flat}"
    local trove_durable_queues="${3:-false}"
    local trove_gateway_hostname="${4:-trove.cluster.local}"
    local trove_os_endpoint_type="${5:-internal}" # internal
    local hyperconverged_telemetry_setup="${HYPERCONVERGED_TELEMETRY_SETUP}"

    {
        cat << JUMP_HOST_EOF
# check if trove is to be installed, otherwise exit cleanly
if ! grep "trove: true" /etc/genestack/openstack-components.yaml &>/dev/null; then
    echo "Trove not installed, exiting Trove setup function for ${lab_name_prefix}-0"
    exit 0
fi

set -e
# activate environment for openstack commands
source /opt/genestack/scripts/genestack.rc

echo "Running playbook for Trove secret prerequisites"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_secrets \
    -e "trove_region_name=${trove_region_name}"
echo "Running playbook for trove_mgmt_network"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_mgmt_network \
    -e "trove_region_name=${trove_region_name} trove_mgmt_public_network_name=${public_provider_net_name}"
echo "Running playbook for trove_security_groups"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_security_groups \
    -e "trove_region_name=${trove_region_name}"
echo "Running playbook for trove_helm_config"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_helm_config \
    -e "trove_region_name=${trove_region_name} trove_durable_queues=${trove_durable_queues}"
echo "Running playbook for trove_gateway"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_gateway \
    -e "trove_region_name=${trove_region_name} trove_gateway_hostname=${trove_gateway_hostname}"

# if Telemtry is enabled, then we need to tweak the Trove overrides for the
# oslo_messaging_notifications driver
if [[ "${hyperconverged_telemetry_setup}" = "true" ]]; then
    sed -i '/oslo_messaging_notifications:/,/^[a-zA-Z0-9_]/ s/driver: noop/driver: messagingv2/' \
        /etc/genestack/helm-configs/trove/trove-helm-overrides.yaml
fi

echo "Installing Trove via Helm chart"
/opt/genestack/bin/install.sh --service trove

# on jump host, may need to run
# > kubectl get pods -A | grep "trove-api\|trove-cond\|trove-task\|trove-mgmt" | awk '{print$2}' | xargs kubectl delete pod -n openstack

echo "Running playbook for trove_client"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_client \
    -e "trove_region_name=${trove_region_name}"

echo "Running playbook for database flavors"
# add force_create_flavors=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_flavors \
    -e "trove_region_name=${trove_region_name} trove_os_endpoint_type=${trove_os_endpoint_type}"

echo "Running playbook for trove_image_build (MySQL 8.4)"
# add force_rebuild_image=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_image_build \
    -e "trove_region_name=${trove_region_name} trove_datastore_name=mysql"
echo "Running playbook for trove_datastore (MySQL 8.4)"
# add force_create_dsv=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_datastore \
    -e "trove_region_name=${trove_region_name} trove_datastore_name=mysql"

echo "Running playbook for trove_image_build (MariaDB 11.8)"
# add force_rebuild_image=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_image_build \
    -e "trove_region_name=${trove_region_name} trove_datastore_name=mariadb"
echo "Running playbook for trove_datastore (MariaDB 11.8)"
# add force_create_dsv=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_datastore \
    -e "trove_region_name=${trove_region_name} trove_datastore_name=mariadb"

# Build + upload the Percona guest image, then register the datastore version
# (Percona Server 8.4 - a drop-in MySQL 8.4 fork; reuses the MySQL guest-agent
# manager and my.cnf templates. MySQL remains the default datastore.)
echo "Running playbook for trove_image_build (Percona Server 8.4)"
# add force_rebuild_image=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_image_build \
    -e "trove_region_name=${trove_region_name} trove_datastore_name=percona"
echo "Running playbook for trove_datastore (Percona Server 8.4)"
# add force_create_dsv=true when needed
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_datastore \
    -e "trove_region_name=${trove_region_name} trove_datastore_name=percona"

echo "Running playbook for trove_keypair"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_keypair \
    -e "trove_region_name=${trove_region_name} trove_os_endpoint_type=${trove_os_endpoint_type}"
echo "Running playbook for trove_ssh_key_distribute"
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
    --tags trove_ssh_key_distribute \
    -e "trove_region_name=${trove_region_name}"
JUMP_HOST_EOF
    } | _ssh bash
}
